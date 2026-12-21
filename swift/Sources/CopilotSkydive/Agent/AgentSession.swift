import AppKit
import CoreGraphics
import Foundation

private struct PendingToolCall: Sendable {
    let callID: String
    let name: String
    let argumentsJSON: String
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

/// End-to-end single-process Agent session orchestrator bridging AudioCaptureEngine,
/// RealtimeClient, ScreenCaptureManager, AXInspector, VisionOCR, ElementGrounder,
/// CloudGrounder, DesktopActions, ActionGate, TelemetryLogger, and the native Liquid Glass UI (`AppState`).
@MainActor
public final class AgentSession {
    public let state: AppState
    public let telemetry: TelemetryLogger
    public let actionGate: ActionGate

    private let config: EnvConfig
    private let realtime: RealtimeTransport
    private let cloudGrounder: CloudGrounder
    private let audio: AudioCaptureEngine
    private let captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)?
    private let captureFrameWithWidthHook: (@Sendable (Bool, Int) async -> CapturedFrame?)?
    private let frontmostAppProvider: (@Sendable () -> AppIdentity)?
    private let testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)?
    private let micPermissionHook: (@Sendable () async -> Bool)?
    private let audioStartHook: (@Sendable () throws -> Void)?

    private var activeTurnTask: Task<Void, Never>?
    private var speechPrewarmTask: Task<CapturedFrame?, Never>?
    private var toolRunnerTask: Task<Void, Never>?
    private var escapeMonitor: GlobalEscapeMonitor?
    private var pendingToolQueue: [PendingToolCall] = []
    private var turnEpoch: UInt64 = 0
    private var responseInFlight = false
    private var pendingResponseCreateAfterDone = false

    public private(set) var speechOnsetSnapshot: SpeechOnsetSnapshot?
    public private(set) var turnDefaultTargetApp: AppIdentity?
    private var prewarmedFrame: CapturedFrame?
    private var latestFrame: CapturedFrame?
    private var failedClickCoordsByTarget: [String: [CGPoint]] = [:]
    private var stepCount = 0
    private let maxToolSteps = 16
    private var streamingBuffer = ""
    private var transcriptBuffer = ""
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
        actionGate: ActionGate = .shared,
        captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)? = nil,
        captureFrameWithWidthHook: (@Sendable (Bool, Int) async -> CapturedFrame?)? = nil,
        frontmostAppProvider: (@Sendable () -> AppIdentity)? = nil,
        testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)? = nil,
        micPermissionHook: (@Sendable () async -> Bool)? = nil,
        audioStartHook: (@Sendable () throws -> Void)? = nil
    ) {
        self.state = state
        self.config = config
        let auth = AuthProvider(config: config)
        self.realtime = realtime ?? RealtimeClient(config: config, auth: auth)
        self.cloudGrounder = cloudGrounder ?? CloudGrounder(config: config, auth: auth)
        self.telemetry = telemetry
        self.actionGate = actionGate
        self.captureFrameHook = captureFrameHook
        self.captureFrameWithWidthHook = captureFrameWithWidthHook
        self.frontmostAppProvider = frontmostAppProvider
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
        state.audioRMS = 0
        state.audioPeak = 0
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = .idle
        state.statusText = "就绪 · ⌥Space 唤醒"
        Task {
            await realtime.cancelResponse()
        }
    }

    public func interrupt() {
        GlassChimes.shared.play(.stop)
        _ = actionGate.triggerEmergencyStop(reason: "interrupt")
        actionGate.resetEmergencyStop()
        cancelExecutionTasks()
        state.agentCursorVisible = false
        state.agentActionLabel = nil
        state.phase = isVoiceLiveActive ? (state.isMuted ? .muted : .listening) : .idle
        state.statusText = isVoiceLiveActive ? "已打断 · 继续聆听" : "已中断"
        telemetry.logEvent("turn.interrupt")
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

        actionGate.resetEmergencyStop()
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

                let front = self.currentFrontmostApp()
                self.turnDefaultTargetApp = front
                self.telemetry.newTurn(source: "text", prompt: prompt, frontmostApp: front.name)
                self.telemetry.logUserInput(source: "text", text: prompt, isFinal: true)

                let enriched = Self.formatEnrichedUserMessage(prompt: prompt, app: front)
                self.responseInFlight = true
                try await self.realtime.sendUserText(enriched, attachedJPEG: frame?.jpegData, triggerResponse: true)
            } catch {
                guard !Task.isCancelled, self.turnEpoch == epoch else { return }
                self.responseInFlight = false
                self.state.phase = .idle
                self.state.lastError = error.localizedDescription
                self.state.statusText = "请求失败"
                self.state.streamingAnswer = "连接云端实时引擎失败：\(error.localizedDescription)"
                self.telemetry.logError(error.localizedDescription, context: "submitTextPrompt")
            }
        }
    }

    public func shutdown() {
        stopGlobalEscapeMonitor()
        _ = actionGate.inputTracker.releaseAllHeldInputsAtomically()
        cancelExecutionTasks()
        setVoiceLiveActive(false)
        audio.stop()
        ScreenCaptureManager.shared.stopStream()
        Task { await realtime.disconnect() }
    }

    /// Exposes event dispatch for deterministic offline unit testing with a mock `RealtimeTransport`.
    public func dispatchEventForTesting(_ event: RealtimeEvent) {
        handleRealtimeEvent(event)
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
        if let provider = frontmostAppProvider {
            return provider()
        }
        let front = AXInspector.shared.frontmostApp()
        return AppIdentity(name: front.name, bundleID: front.bundleID, pid: front.pid)
    }

    /// Formats the user prompt with frontmost app metadata + dynamic shortcut context when available.
    public nonisolated static func formatEnrichedUserMessage(prompt: String, app: AppIdentity) -> String {
        if let shortcuts = ToolSchemas.shortcutContext(bundleID: app.bundleID, appName: app.name) {
            return "[Frontmost app: \(app.name)]\n\(shortcuts)\n\(prompt)"
        }
        return "[Frontmost app: \(app.name)] \(prompt)"
    }

    /// Formats the voice screenshot attachment caption with onset frontmost app metadata + dynamic shortcut context.
    public nonisolated static func formatVoiceAttachmentCaption(app: AppIdentity) -> String {
        if let shortcuts = ToolSchemas.shortcutContext(bundleID: app.bundleID, appName: app.name) {
            return "[Frontmost app: \(app.name)] Current desktop screenshot for the user's voice request\n\(shortcuts)"
        }
        return "[Frontmost app: \(app.name)] Current desktop screenshot for the user's voice request"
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

    private func logSessionStartIfNeeded() {
        guard !sessionStartLogged else { return }
        sessionStartLogged = true
        telemetry.logSessionStart(backend: config.backend, grounder: config.grounderDeployment)
    }

    private func cancelExecutionTasks() {
        turnEpoch &+= 1
        activeTurnTask?.cancel()
        activeTurnTask = nil
        speechPrewarmTask?.cancel()
        speechPrewarmTask = nil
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

    private func captureScreen(
        fresh: Bool,
        maxWidth: Int = ScreenCaptureManager.defaultMaxWidth
    ) async -> CapturedFrame? {
        let raw: CapturedFrame?
        if let widthHook = captureFrameWithWidthHook {
            raw = await widthHook(fresh, maxWidth)
        } else if let hook = captureFrameHook {
            raw = await hook(fresh)
        } else {
            let mode: CaptureQualityMode = maxWidth >= ScreenCaptureManager.highDetailMaxWidth ? .highDetail : .standard
            raw = try? await ScreenCaptureManager.shared.captureFrame(fresh: fresh, maxWidth: maxWidth, mode: mode)
        }
        guard let frame = raw else { return nil }
        if frame.frameGeneration == 0 {
            let front = currentFrontmostApp()
            return frame.withContext(
                frameGeneration: actionGate.currentGeneration,
                activeWindowID: frame.activeWindowID,
                activeAppPID: frame.activeAppPID ?? (front.pid > 0 ? front.pid : nil),
                windowFrame: frame.windowFrame
            )
        }
        return frame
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
            telemetry.logEvent("realtime.disconnected", fields: ["reason": reason])

        case .speechStarted:
            // Immediately snapshot the onset app PID & speculatively prewarm a hot frame at speech start
            // so moving the cursor away while talking never causes target context drift.
            transcriptBuffer = ""
            streamingBuffer = ""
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
            speechPrewarmTask?.cancel()
            speechPrewarmTask = Task { [weak self] in
                guard let self else { return nil }
                let captured = await self.captureScreen(fresh: false)
                guard !Task.isCancelled else { return nil }
                self.prewarmedFrame = captured
                if self.speechOnsetSnapshot?.capturedAt == onsetTime {
                    self.speechOnsetSnapshot = self.speechOnsetSnapshot?.withPrewarmedFrame(captured)
                }
                return captured
            }

        case .speechStopped:
            // Voice first-turn closed loop: consume speech-onset snapshot (onsetAppPID + prewarmed frame)
            // before explicitly sending `response.create` (since `turn_detection.create_response = false`).
            let capturedOnset = speechOnsetSnapshot
            let inflightPrewarm = speechPrewarmTask
            speechOnsetSnapshot = nil
            speechPrewarmTask = nil

            actionGate.resetEmergencyStop()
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
                let resolvedPrewarm: CapturedFrame?
                if let snapFrame = capturedOnset?.prewarmedFrame, (now - snapFrame.capturedAt) < 4.0 {
                    resolvedPrewarm = snapFrame
                } else if let pre = self.prewarmedFrame, (now - pre.capturedAt) < 4.0 {
                    resolvedPrewarm = pre
                } else if let inflight = inflightPrewarm {
                    resolvedPrewarm = await inflight.value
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
                }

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
                do {
                    if let jpeg = frame?.jpegData {
                        try await self.realtime.sendScreenAttachment(
                            jpeg,
                            caption: Self.formatVoiceAttachmentCaption(app: targetApp)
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
                }
            }

        case .userTranscript(let text, let isFinal):
            if isFinal {
                transcriptBuffer = text
                state.lastUserPrompt = text
                telemetry.logUserInput(source: "voice", text: text, isFinal: true)
            } else {
                transcriptBuffer += text
                state.liveTranscript = transcriptBuffer
            }

        case .responseCreated:
            responseInFlight = true

        case .assistantTextDelta(let delta):
            if state.phase == .thinking || state.phase == .listening {
                state.phase = .responding
            }
            streamingBuffer += delta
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
            pendingToolQueue.append(PendingToolCall(callID: callID, name: name, argumentsJSON: argsJSON))
            startToolRunnerIfNeeded(epoch: turnEpoch)

        case .responseDone:
            responseInFlight = false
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
            telemetry.logError(msg, context: "realtime.event")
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
        state.phase = .working
        state.statusText = toolStatusLabel(name, args: args)

        let guardObj = InterruptGuard(escapeDetector: actionGate.escapeDetector)
        var attachedJPEG: Data? = nil
        var resultDict: [String: Any] = ["ok": true]
        var logSource: String? = nil
        var logX: Double? = nil
        var logY: Double? = nil
        var logScreenChanged: Bool? = nil
        var logTarget: String? = args["target"] as? String

        if let hook = testToolHook, let custom = await hook(name, args) {
            resultDict = custom
        } else {
            switch name {
            case "see_screen":
                let detail = args["detail"] as? String
                let explicitMaxW = (args["max_width"] as? NSNumber)?.intValue
                let requestedWidth = Self.resolveSeeScreenMaxWidth(detail: detail, explicitMaxWidth: explicitMaxW)
                if let frame = await captureScreen(fresh: true, maxWidth: requestedWidth) {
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
                let front = currentFrontmostApp()
                let frame = await captureScreen(fresh: false)
                if let frame { latestFrame = frame }
                let displayRect = frame?.geometry.screenRect
                let frameGen = frame?.frameGeneration ?? actionGate.currentGeneration
                let maxEls = max(20, min(180, limit))
                let elements = await DesktopActions.performOffMain {
                    AXInspector.shared.inspectUI(
                        pid: front.pid,
                        displayRect: displayRect,
                        maxElements: maxEls,
                        frameGeneration: frameGen
                    )
                }
                var res: [String: Any] = [
                    "ok": true,
                    "frontmost_app": front.name,
                    "frame_generation": frameGen,
                    "count": elements.count,
                    "elements": AXInspector.shared.formatInspectUI(elements, limit: limit)
                ]
                if let shortcuts = ToolSchemas.shortcutContext(bundleID: front.bundleID, appName: front.name) {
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
                let liveWindowSnap = await DesktopActions.performOffMain {
                    ActionGate.captureActiveWindowSnapshot()
                }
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

                    let beforeThumb = frame.thumbnail
                    let savedCursor = DesktopActions.currentCursor()
                    state.agentCursorVisible = true
                    state.agentActionLabel = target ?? (elID.map { "#\($0)" } ?? "点击")
                    state.agentCursorTarget = grounded.screenPoint
                    try? await Task.sleep(nanoseconds: 140_000_000)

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

                    // Final 1ms pre-click hard verification: confirm AX element at (x, y) belongs to target PID
                    let hitCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                        actionGate.verifyClickTarget(
                            at: grounded.screenPoint,
                            expectedPID: front.pid,
                            targetDescription: target,
                            allowSystemChrome: allowSystemChrome
                        )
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
                    let hitDesc = await DesktopActions.performOffMain {
                        AXInspector.shared.elementAt(screenPoint: grounded.screenPoint)
                    }
                    let clickedOK = await DesktopActions.clickAsync(
                        at: grounded.screenPoint,
                        button: button,
                        count: count,
                        modifiers: mods,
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
                    let nextGen = actionGate.advanceGeneration(reason: "click")

                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed

                    let afterApp = currentFrontmostApp().name
                    let imgPt = frame.geometry.toImage(screenX: grounded.screenPoint.x, screenY: grounded.screenPoint.y)
                    let normalizedY = imgPt.y / Double(max(1, frame.geometry.imageHeight))
                    var outcome = Self.evaluateClickOutcome(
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
                    outcome["frame_generation"] = nextGen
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

                let front = currentFrontmostApp()
                // Pre-typing focused control hard check (editable control required; password fields unconditionally blocked)
                let focusCheck = await DesktopActions.performOffMain { [actionGate = self.actionGate] in
                    actionGate.verifyTextInputTarget(expectedPID: front.pid > 0 ? front.pid : nil)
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
                    let typedOK = await DesktopActions.typeTextAsync(text, submit: submit, guard: guardObj)
                    if !typedOK {
                        resultDict = [
                            "ok": false,
                            "interrupted": true,
                            "reason": guardObj.interruptReason ?? "用户打断操作"
                        ]
                        break
                    }
                    let nextGen = actionGate.advanceGeneration(reason: "type_text")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 600)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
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
                let beforeThumb = latestFrame?.thumbnail
                let pressedOK = await DesktopActions.pressKeysAsync(keys, repeatCount: rep, guard: guardObj)
                if !pressedOK {
                    resultDict = [
                        "ok": false,
                        "interrupted": true,
                        "reason": guardObj.interruptReason ?? "用户打断操作"
                    ]
                    break
                }
                let nextGen = actionGate.advanceGeneration(reason: "press_keys")
                let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                attachedJPEG = postJPEG
                logScreenChanged = changed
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
                let beforeThumb = latestFrame?.thumbnail
                var pt: CGPoint? = nil
                if let t = target, let frame = await ensureFrame() {
                    let front = currentFrontmostApp()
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
                await DesktopActions.scrollAsync(at: pt, dx: dx, dy: dy, guard: guardObj)
                let nextGen = actionGate.advanceGeneration(reason: "scroll")
                let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 550)
                attachedJPEG = postJPEG
                logScreenChanged = changed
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
                        try? await Task.sleep(nanoseconds: 100_000_000)
                        if Task.isCancelled || self.turnEpoch != epoch { return }
                        state.agentCursorTarget = b
                        let draggedOK = await DesktopActions.dragAsync(from: a, to: b, guard: guardObj)
                        if !draggedOK {
                            resultDict = [
                                "ok": false,
                                "interrupted": true,
                                "reason": guardObj.interruptReason ?? "用户打断操作"
                            ]
                            break
                        }
                        let nextGen = actionGate.advanceGeneration(reason: "drag")
                        let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                        attachedJPEG = postJPEG
                        logScreenChanged = changed
                        resultDict = [
                            "ok": true,
                            "screen_changed": changed,
                            "frame_generation": nextGen,
                            "frontmost_app": currentFrontmostApp().name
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
                switch await DesktopActions.openAppAsync(named: appName) {
                case .success(let msg):
                    try? await Task.sleep(nanoseconds: 350_000_000)
                    let nextGen = actionGate.advanceGeneration(reason: "open_app")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 750)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    let newFront = currentFrontmostApp()
                    turnDefaultTargetApp = newFront
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen,
                        "frontmost_app": newFront.name
                    ]
                case .failure(let err):
                    resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "open_url":
                let rawURL = (args["url"] as? String) ?? ""
                switch DesktopActions.openURL(rawURL) {
                case .success(let msg): resultDict = ["ok": true, "message": msg]
                case .failure(let err): resultDict = ["ok": false, "error": err.localizedDescription]
                }

            case "menu_action":
                let path = (args["path"] as? [String]) ?? []
                let beforeThumb = latestFrame?.thumbnail
                let res = await DesktopActions.performOffMain {
                    AXInspector.shared.triggerMenuAction(path: path)
                }
                switch res {
                case .success(let msg):
                    let nextGen = actionGate.advanceGeneration(reason: "menu_action")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 700)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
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
                    let msg = await DesktopActions.performOffMain {
                        AXInspector.shared.focusWindow(appName: appArg, titleContains: titleArg)
                    }
                    let nextGen = actionGate.advanceGeneration(reason: "focus_window")
                    let (changed, postJPEG) = await capturePostActionFrame(beforeThumbnail: beforeThumb, timeoutMs: 650)
                    attachedJPEG = postJPEG
                    logScreenChanged = changed
                    let newFront = currentFrontmostApp()
                    turnDefaultTargetApp = newFront
                    resultDict = [
                        "ok": true,
                        "message": msg,
                        "screen_changed": changed,
                        "frame_generation": nextGen,
                        "frontmost_app": newFront.name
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
            error: errStr
        )

        let outJSON = encodeJSON(resultDict)
        try? await realtime.sendToolOutput(
            callID: callID,
            outputJSON: outJSON,
            attachedJPEG: attachedJPEG,
            triggerResponse: false
        )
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
