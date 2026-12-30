import CoreGraphics
import Foundation

/// Composite `RealtimeTransport` implementing `responses-direct`:
/// - Voice capture -> `AzureTranscriptionClient` (`azure-streaming-asr` over Voice Live v1),
///   connected lazily on demand when voice audio is streamed so pure-text (`⌥K`) turns never block
///   on the transcription WebSocket handshake.
/// - Vision + reasoning -> `ResponsesClient` (`gpt-4.1` over Azure `/openai/v1/responses` SSE)
/// - Command protocol -> `Skydive-Wire v1` line-streaming DSL
/// - Locked reasoning effort: keeps `reasoning.effort` pinned to the configured baseline (default `.none`)
///   for the entire session so Azure Prompt Cache hits stay locked in the same KV cache slot.
public actor ResponsesVoiceDirectTransport: RealtimeTransport {
    private enum ChildEvent: Sendable {
        case transcription(AzureTranscriptionEvent, telemetryUtteranceID: String?)
        case responses(RealtimeEvent, UInt64?)
    }

    public let transcriptionClient: any AzureTranscriptionTransport
    public let responsesClient: ResponsesClient

    private let config: EnvConfig
    private let telemetry: TelemetryLogger
    private let baseReasoningEffort: ResponsesReasoningEffort
    private let userCustomInstructions: String?
    private var frozenMemorySnapshot: String?
    private let memorySnapshotLoader: (@Sendable () -> String?)?
    private var lastSyncedPictureWidth: Int?
    private var lastSyncedPictureHeight: Int?
    private var lastSyncedPointsPerPixel: Double?
    private var lastSyncedCursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved()

    private final class AtomicLatencySlot: @unchecked Sendable {
        enum State {
            case empty
            case value(Double?)
        }

        private let lock = NSLock()
        private var state: State = .empty

        func store(_ value: Double?) {
            lock.lock()
            state = .value(value)
            lock.unlock()
        }

        func take() -> State {
            lock.lock()
            let current = state
            state = .empty
            lock.unlock()
            return current
        }

        func clear() {
            lock.lock()
            state = .empty
            lock.unlock()
        }
    }

    private final class AtomicMetricsSlot: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: SpeechUtteranceMetrics?

        func store(_ value: SpeechUtteranceMetrics?) {
            lock.lock()
            stored = value
            lock.unlock()
        }

        func peek() -> SpeechUtteranceMetrics? {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }

        func clear() {
            lock.lock()
            stored = nil
            lock.unlock()
        }
    }

    private var contextualEventHandler: (@Sendable (RealtimeEvent, UInt64?, String?) -> Void)?
    private var childHandlersWired = false
    private var childEventContinuation: AsyncStream<ChildEvent>.Continuation?
    private var childEventPumpTask: Task<Void, Never>?
    private var isConnected = false
    private var isTranscriptionConnected = false
    private var voiceTranscriptionStopped = false
    private var voiceConnectEpoch: UInt64 = 0
    private var transcriptionConnectTask: Task<Void, Error>?
    private var backgroundPrewarmTask: Task<Void, Never>?
    private var backgroundPrewarmTaskID: UUID?
    private var explicitPrewarmTasks: [UUID: Task<Void, Never>] = [:]
    private var pendingVoiceChunks: [Data] = []
    private var isDrainingPendingVoice = false
    private var partialTranscriptBuffer = StreamingPartialTranscriptBuffer()
    private var activePartialItemID: String?
    private var partialTelemetryUtteranceID: String?
    private var isVoiceSpeechActive = false
    private var lastSpeechStoppedMetrics: (uid: String?, metrics: SpeechUtteranceMetrics)?
    private let lastEndpointLatencySlot = AtomicLatencySlot()
    private let lastSpeechStoppedMetricsSlot = AtomicMetricsSlot()

    deinit {
        childEventContinuation?.finish()
        childEventPumpTask?.cancel()
        transcriptionConnectTask?.cancel()
        backgroundPrewarmTask?.cancel()
        for task in explicitPrewarmTasks.values {
            task.cancel()
        }
    }

    private nonisolated static func normalizeMemorySnapshot(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    public init(
        config: EnvConfig = .shared,
        auth: AuthProvider? = nil,
        telemetry: TelemetryLogger = .shared,
        vfsMemory: VFSMemoryStore? = nil,
        memorySnapshot: String? = nil,
        userCustomInstructions: String? = nil,
        transcriptionClient: (any AzureTranscriptionTransport)? = nil,
        responsesClient: ResponsesClient? = nil
    ) {
        let resolvedAuth = auth ?? AuthProvider(config: config)
        self.config = config
        self.telemetry = telemetry
        self.baseReasoningEffort = config.responsesReasoningEffort
        self.userCustomInstructions = userCustomInstructions

        let resolvedLoader: (@Sendable () -> String?)?
        let resolvedSnapshot: String?
        if let memorySnapshot {
            resolvedSnapshot = Self.normalizeMemorySnapshot(memorySnapshot)
            if let vfsMemory {
                resolvedLoader = { Self.normalizeMemorySnapshot(vfsMemory.readLongTermMemorySnapshotSync()) }
            } else {
                resolvedLoader = nil
            }
        } else if let vfsMemory {
            let loader: @Sendable () -> String? = {
                Self.normalizeMemorySnapshot(vfsMemory.readLongTermMemorySnapshotSync())
            }
            resolvedSnapshot = loader()
            resolvedLoader = loader
        } else if NSClassFromString("XCTestCase") == nil {
            let loader: @Sendable () -> String? = {
                Self.normalizeMemorySnapshot(VFSMemoryStore.readLongTermMemorySnapshotSync())
            }
            resolvedSnapshot = loader()
            resolvedLoader = loader
        } else {
            resolvedSnapshot = nil
            resolvedLoader = nil
        }
        self.frozenMemorySnapshot = resolvedSnapshot
        self.memorySnapshotLoader = resolvedLoader

        if let transcriptionClient {
            self.transcriptionClient = transcriptionClient
        } else {
            self.transcriptionClient = AzureTranscriptionClient(
                config: config,
                configuration: Self.makeTranscriptionConfiguration(config: config),
                auth: resolvedAuth,
                telemetry: telemetry
            )
        }

        if let responsesClient {
            self.responsesClient = responsesClient
        } else {
            let initialGeometry = Self.predictLiveMainDisplayPictureGeometry(config: config)
            if let initialGeometry {
                self.lastSyncedPictureWidth = initialGeometry.width
                self.lastSyncedPictureHeight = initialGeometry.height
                self.lastSyncedPointsPerPixel = initialGeometry.displayPointsPerPixel
            }
            self.responsesClient = ResponsesClient(
                config: config,
                auth: resolvedAuth,
                model: config.responsesModel,
                instructions: Self.makeSystemInstructions(
                    config: config,
                    pictureWidth: initialGeometry?.width,
                    pictureHeight: initialGeometry?.height,
                    displayPointsPerPixel: initialGeometry?.displayPointsPerPixel ?? 1.0,
                    userCustomInstructions: userCustomInstructions,
                    memorySnapshot: resolvedSnapshot
                ),
                userCustomInstructions: userCustomInstructions,
                reasoningEffort: config.responsesReasoningEffort,
                maxRetainedScreenshots: config.responsesMaxRetainedScreenshots,
                imageWatermarkThreshold: config.responsesImageWatermarkThreshold,
                imageWatermarkRetainCount: config.responsesImageWatermarkRetainCount,
                defaultImageDetail: config.responsesImageDetail,
                telemetry: telemetry,
                memorySnapshot: resolvedSnapshot
            )
        }
    }

    // MARK: - Pure Configuration Builders

    /// Predicts the exact `(pictureWidth, pictureHeight, displayPointsPerPixel)` that `ScreenCaptureManager`
    /// and `syncPictureGeometry` will compute for a display, so cold-start KV Cache warmup matches Turn 1's
    /// Tier-1 system instructions byte-for-byte before the first screenshot is captured.
    internal static func predictPictureGeometry(
        logicalWidth: Double,
        logicalHeight: Double,
        backingScale: Double,
        captureMaxWidth: Int
    ) -> (width: Int, height: Int, displayPointsPerPixel: Double)? {
        guard logicalWidth >= 320, logicalHeight >= 180, logicalWidth.isFinite, logicalHeight.isFinite else {
            return nil
        }
        let clampedScale = max(1.0, backingScale.isFinite ? backingScale : 1.0)
        let pixelSize = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: Int(logicalWidth.rounded()),
            logicalHeight: Int(logicalHeight.rounded()),
            backingScale: clampedScale,
            targetMaxWidth: captureMaxWidth
        )
        let w = max(1, pixelSize.width)
        let h = max(1, pixelSize.height)
        let ppp = (logicalWidth / Double(w) * 100.0).rounded() / 100.0
        return (w, h, max(0.05, ppp))
    }

    private static func predictLiveMainDisplayPictureGeometry(
        config: EnvConfig
    ) -> (width: Int, height: Int, displayPointsPerPixel: Double)? {
        guard !TelemetryLogger.isRunningUnderXCTest else { return nil }
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        if let cursor = CGEvent(source: nil)?.location {
            var count: UInt32 = 0
            var pointedDisplay: CGDirectDisplayID = displayID
            if CGGetDisplaysWithPoint(cursor, 1, &pointedDisplay, &count) == .success, count > 0 {
                displayID = pointedDisplay
            }
        }
        let bounds = CGDisplayBounds(displayID)
        guard bounds.width >= 320, bounds.height >= 180 else { return nil }
        let mode = CGDisplayCopyDisplayMode(displayID)
        let backingScale: Double
        if let mode, mode.pixelWidth > 0, bounds.width > 0 {
            backingScale = max(1.0, Double(mode.pixelWidth) / Double(bounds.width))
        } else {
            backingScale = 1.0
        }
        return predictPictureGeometry(
            logicalWidth: Double(bounds.width),
            logicalHeight: Double(bounds.height),
            backingScale: backingScale,
            captureMaxWidth: config.captureMaxWidth
        )
    }

    /// Builds Skydive Tier-1 session system instructions for `ResponsesClient`.
    public static func makeSystemInstructions(
        config: EnvConfig = .shared,
        frontmostBundleID: String? = nil,
        frontmostAppName: String? = nil,
        cursorSpeedPreset: CursorSpeedPreset = CursorSpeedPreset.loadSaved(),
        pictureWidth: Int? = nil,
        pictureHeight: Int? = nil,
        displayPointsPerPixel: Double = 1.0,
        userCustomInstructions: String? = nil,
        memorySnapshot: String? = nil
    ) -> String {
        let resolvedWidth = max(320, pictureWidth ?? config.captureMaxWidth)
        let resolvedHeight = max(180, pictureHeight ?? Int((Double(resolvedWidth) * 9.0 / 16.0).rounded()))
        var customParts: [String] = []
        if let appName = frontmostAppName, !appName.isEmpty {
            if let bundleID = frontmostBundleID, !bundleID.isEmpty {
                customParts.append("Current frontmost app: \(appName) (\(bundleID)).")
            } else {
                customParts.append("Current frontmost app: \(appName).")
            }
        }
        if let extra = userCustomInstructions?.trimmingCharacters(in: .whitespacesAndNewlines), !extra.isEmpty {
            customParts.append(extra)
        }
        return SkydiveSystemPrompt.buildSessionPrompt(
            config: SkydiveSystemPrompt.SessionConfiguration(
                cursorSpeedPreset: cursorSpeedPreset,
                displayPointsPerPixel: displayPointsPerPixel,
                pictureWidth: resolvedWidth,
                pictureHeight: resolvedHeight,
                userCustomInstructions: customParts.isEmpty ? nil : customParts.joined(separator: "\n"),
                memorySnapshot: memorySnapshot,
                replyActionOrder: config.replyActionOrder
            )
        )
    }

    /// Synchronizes Tier-1 system instructions with actual captured frame geometry.
    /// Threads the startup-frozen `frozenMemorySnapshot` without re-reading disk, preserving Azure Prompt Cache.
    @discardableResult
    public func syncPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Int? {
        lastSyncedPictureWidth = pictureWidth
        lastSyncedPictureHeight = pictureHeight
        lastSyncedPointsPerPixel = displayPointsPerPixel
        lastSyncedCursorSpeedPreset = cursorSpeedPreset
        let updated = Self.makeSystemInstructions(
            config: config,
            cursorSpeedPreset: cursorSpeedPreset,
            pictureWidth: pictureWidth,
            pictureHeight: pictureHeight,
            displayPointsPerPixel: displayPointsPerPixel,
            userCustomInstructions: userCustomInstructions,
            memorySnapshot: frozenMemorySnapshot
        )
        let changed = await responsesClient.setInstructionsCheckingChange(updated)
        if changed && isConnected {
            let shouldRewarm = await responsesClient.shouldAutoRewarmAfterInstructionChange()
            if isConnected && shouldRewarm {
                scheduleBackgroundPrewarm(includeConnectionPrewarm: false, forceRestart: true)
            }
        }
        return updated.count
    }

    /// Constructs `AzureTranscriptionConfiguration` from `EnvConfig`.
    public static func makeTranscriptionConfiguration(config: EnvConfig) -> AzureTranscriptionConfiguration {
        var vadConfig = HybridVoiceActivityDetector.Configuration.default
        vadConfig.minUtterancePeakRMS = config.vadMinUtterancePeakRMS
        return AzureTranscriptionConfiguration(
            rawModel: config.transcriptionModel,
            language: config.transcriptionLanguage,
            sampleRate: 24_000,
            turnDetectionMode: config.transcriptionTurnDetectionMode,
            vadConfiguration: vadConfig,
            idleDormancySeconds: config.transcriptionIdleDormancySeconds,
            commitFinalTimeoutSeconds: AzureTranscriptionConfiguration.resolveCommitFinalTimeoutSeconds(from: config)
        )
    }

    // MARK: - RealtimeTransport Conformance

    public func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {
        self.contextualEventHandler = { event, _, _ in handler(event) }
        await ensureChildHandlersWired()
    }

    public func setVersionedEventHandler(_ handler: @escaping @Sendable (RealtimeEvent, UInt64?) -> Void) async {
        self.contextualEventHandler = { event, generation, _ in handler(event, generation) }
        await ensureChildHandlersWired()
    }

    public func setContextualEventHandler(
        _ handler: @escaping @Sendable (RealtimeEvent, UInt64?, String?) -> Void
    ) async {
        self.contextualEventHandler = handler
        await ensureChildHandlersWired()
    }

    public nonisolated func reserveResponseGeneration() -> UInt64? {
        responsesClient.reserveResponseGeneration()
    }

    private func emitEvent(
        _ event: RealtimeEvent,
        responseGeneration: UInt64? = nil,
        telemetryUtteranceID: String? = nil
    ) {
        contextualEventHandler?(event, responseGeneration, telemetryUtteranceID)
    }

    public func setDormancyHandler(_ handler: @escaping @Sendable (Bool) -> Void) async {
        await transcriptionClient.setDormancyHandler(handler)
    }

    /// Connects the Responses SSE transport immediately without blocking on the voice transcription
    /// WebSocket handshake (transcription connects lazily on first audio/voice operation).
    public func connect() async throws {
        await ensureChildHandlersWired()
        try await responsesClient.connect()
        isConnected = true
        // Non-blocking cold-start prewarm: warm Tier-1 KV Cache + TLS 1.3 + HTTP/2 + Auth before Turn 1.
        scheduleBackgroundPrewarm(
            includeConnectionPrewarm: true,
            connectionMaxIdleSeconds: 45,
            forceRestart: false
        )
        emitEvent(.connected(backend: "Responses Direct (\(config.responsesModel))"))
    }

    /// Prewarms Tier-1 KV Cache (when enabled and not yet warmed/used) and the pooled TLS 1.3 + HTTP/2
    /// socket for `ResponsesClient` without touching voice STT.
    /// Skips falling through to `HEAD` connection prewarm when KV warmup aborted due to an active turn,
    /// cancellation, or explicit disconnect.
    public func prewarmResponsesConnection(maxIdleSeconds: TimeInterval = 45) async {
        let taskID = UUID()
        let client = responsesClient
        let task = Task<Void, Never> {
            guard !Task.isCancelled else { return }
            let outcome = await client.prewarmKVCache()
            guard !Task.isCancelled, outcome.shouldAllowConnectionPrewarmFallback else { return }
            await client.prewarmConnection(maxIdleSeconds: maxIdleSeconds)
        }
        explicitPrewarmTasks[taskID] = task
        defer { explicitPrewarmTasks.removeValue(forKey: taskID) }
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Runs isolated 1-token Tier-1 KV Cache warmup directly on `responsesClient`.
    @discardableResult
    public func prewarmKVCache(
        maxIdleSeconds: TimeInterval = ResponsesClient.defaultKVWarmupMaxIdleSeconds
    ) async -> ResponsesKVWarmupOutcome {
        await responsesClient.prewarmKVCache(maxIdleSeconds: maxIdleSeconds)
    }

    /// Runs an isolated, non-mutating visual KV Cache warmup on `responsesClient` for a static
    /// speech-start screenshot, cancelling any superseded background text-only warmup first.
    @discardableResult
    public func prewarmVisualKVCache(
        jpegData: Data,
        frameHash: String? = nil
    ) async -> ResponsesKVWarmupOutcome {
        cancelAllPrewarmTasks()
        return await responsesClient.prewarmVisualKVCache(
            jpegData: jpegData,
            frameHash: frameHash
        )
    }

    /// Cancels any in-flight visual KV Cache warmup on `responsesClient`.
    public func cancelVisualKVWarmup() async {
        await responsesClient.cancelVisualKVWarmup()
    }

    private func cancelAllPrewarmTasks() {
        backgroundPrewarmTask?.cancel()
        backgroundPrewarmTask = nil
        backgroundPrewarmTaskID = nil
        for task in explicitPrewarmTasks.values {
            task.cancel()
        }
        explicitPrewarmTasks.removeAll()
    }

    private func scheduleBackgroundPrewarm(
        includeConnectionPrewarm: Bool,
        connectionMaxIdleSeconds: TimeInterval = 45,
        forceRestart: Bool
    ) {
        if !forceRestart && backgroundPrewarmTask != nil {
            return
        }
        backgroundPrewarmTask?.cancel()
        let taskID = UUID()
        backgroundPrewarmTaskID = taskID
        let client = responsesClient
        backgroundPrewarmTask = Task { [weak self] in
            defer {
                Task { [weak self] in
                    await self?.clearBackgroundPrewarmTaskIfMatching(taskID)
                }
            }
            guard !Task.isCancelled else { return }
            let outcome = await client.prewarmKVCache()
            guard !Task.isCancelled, outcome.shouldAllowConnectionPrewarmFallback else { return }
            if includeConnectionPrewarm {
                await client.prewarmConnection(maxIdleSeconds: connectionMaxIdleSeconds)
            }
        }
    }

    private func clearBackgroundPrewarmTaskIfMatching(_ id: UUID) {
        guard backgroundPrewarmTaskID == id else { return }
        backgroundPrewarmTask = nil
        backgroundPrewarmTaskID = nil
    }

    /// Lazily establishes the voice transcription WebSocket connection once when voice audio begins.
    public func connectVoiceIfNeeded() async throws {
        await ensureChildHandlersWired()
        if isTranscriptionConnected {
            return
        }
        if let existing = transcriptionConnectTask {
            try await existing.value
            return
        }
        let epoch = voiceConnectEpoch
        voiceTranscriptionStopped = false
        // Kick off non-blocking KV Cache + connection warmup alongside lazy voice handshake.
        scheduleBackgroundPrewarm(
            includeConnectionPrewarm: true,
            connectionMaxIdleSeconds: 45,
            forceRestart: false
        )
        let client = transcriptionClient
        let task = Task<Void, Error> {
            try await client.connect()
        }
        transcriptionConnectTask = task
        do {
            try await task.value
            if voiceConnectEpoch == epoch {
                transcriptionConnectTask = nil
                isTranscriptionConnected = true
            } else if transcriptionConnectTask == nil && !isTranscriptionConnected {
                // Voice was stopped while this handshake was in flight and no newer connect superseded it.
                await client.disconnect()
            }
        } catch {
            if voiceConnectEpoch == epoch {
                transcriptionConnectTask = nil
                isTranscriptionConnected = false
            }
            throw error
        }
    }

    public func isVoiceTranscriptionConnected() -> Bool {
        isTranscriptionConnected
    }

    /// Immediately disconnects the Azure transcription WebSocket and resets local voice buffers/VAD
    /// without disconnecting or resetting `responsesClient`, preserving text-turn conversation state.
    public func stopVoiceTranscription() async {
        isTranscriptionConnected = false
        voiceTranscriptionStopped = true
        voiceConnectEpoch &+= 1
        transcriptionConnectTask?.cancel()
        transcriptionConnectTask = nil
        pendingVoiceChunks.removeAll()
        resetPartialTranscriptState(clearSpeechActive: true)
        lastSpeechStoppedMetrics = nil
        lastSpeechStoppedMetricsSlot.clear()
        lastEndpointLatencySlot.clear()
        await responsesClient.discardAllUnpromotedSpeculativeResponses()
        await transcriptionClient.disconnect()
    }

    public func disconnect() async {
        isConnected = false
        isTranscriptionConnected = false
        voiceTranscriptionStopped = true
        voiceConnectEpoch &+= 1
        transcriptionConnectTask?.cancel()
        transcriptionConnectTask = nil
        cancelAllPrewarmTasks()
        pendingVoiceChunks.removeAll()
        resetPartialTranscriptState(clearSpeechActive: true)
        lastSpeechStoppedMetrics = nil
        lastSpeechStoppedMetricsSlot.clear()
        lastEndpointLatencySlot.clear()
        await transcriptionClient.disconnect()
        await responsesClient.disconnect()
    }

    public func connected() async -> Bool {
        isConnected
    }

    public func appendAudioPCM16(_ pcmData: Data) async {
        guard !pcmData.isEmpty else { return }
        if isTranscriptionConnected && pendingVoiceChunks.isEmpty && !isDrainingPendingVoice {
            await transcriptionClient.appendAudioPCM16(pcmData)
            return
        }
        pendingVoiceChunks.append(pcmData)
        if pendingVoiceChunks.count > 250 {
            pendingVoiceChunks.removeFirst(pendingVoiceChunks.count - 250)
        }
        do {
            try await connectVoiceIfNeeded()
        } catch {
            pendingVoiceChunks.removeAll()
            let detail = error.localizedDescription
            telemetry.logError(detail, context: "ResponsesVoiceDirectTransport.connectVoice")
            emitEvent(.error("\(RealtimeEvent.transcriptionConnectErrorPrefix) \(detail)"))
            return
        }
        await drainPendingVoiceChunks()
    }

    private func drainPendingVoiceChunks() async {
        guard !isDrainingPendingVoice else { return }
        isDrainingPendingVoice = true
        defer { isDrainingPendingVoice = false }
        while isTranscriptionConnected && !pendingVoiceChunks.isEmpty {
            let chunk = pendingVoiceChunks.removeFirst()
            await transcriptionClient.appendAudioPCM16(chunk)
        }
    }

    public func commitAudioBuffer() async throws {
        try await connectVoiceIfNeeded()
        await drainPendingVoiceChunks()
        try await transcriptionClient.commitAudioBuffer()
    }

    public func clearAudioBuffer() async throws {
        pendingVoiceChunks.removeAll()
        resetPartialTranscriptState(clearSpeechActive: true)
        guard isTranscriptionConnected else { return }
        try await transcriptionClient.clearAudioBuffer()
    }

    public func clearVoiceAudioBuffer() async {
        try? await clearAudioBuffer()
    }

    public func sendUserText(_ text: String, attachedJPEG: Data? = nil, triggerResponse: Bool = true) async throws {
        let images = attachedJPEG.flatMap { $0.isEmpty ? nil : [ScreenImageAttachment(jpegData: $0)] } ?? []
        try await sendUserText(text, attachedImages: images, triggerResponse: triggerResponse)
    }

    public func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool = true
    ) async throws {
        try await sendUserText(
            text,
            attachedImages: attachedImages,
            triggerResponse: triggerResponse,
            responseGeneration: nil
        )
    }

    public func sendUserText(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        triggerResponse: Bool = true,
        responseGeneration: UInt64?
    ) async throws {
        if triggerResponse {
            cancelAllPrewarmTasks()
        }
        if !isConnected {
            await ensureChildHandlersWired()
            try await responsesClient.connect()
            isConnected = true
        }
        try await responsesClient.sendUserText(
            text,
            attachedImages: attachedImages,
            triggerResponse: triggerResponse,
            responseGeneration: responseGeneration
        )
    }

    public func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        if !isConnected {
            await ensureChildHandlersWired()
            try await responsesClient.connect()
            isConnected = true
        }
        try await responsesClient.sendScreenAttachment(jpeg, caption: caption)
    }

    public func cancelResponse() async {
        await responsesClient.cancelResponse()
    }

    public func createResponse() async throws {
        cancelAllPrewarmTasks()
        if !isConnected {
            await ensureChildHandlersWired()
            try await responsesClient.connect()
            isConnected = true
        }
        try await responsesClient.createResponse()
    }

    public nonisolated var supportsSpeculativeResponses: Bool { true }

    public nonisolated var speculativeSkipReason: String? {
        responsesClient.speculativeSkipReason
    }

    public nonisolated var rateLimitGate: ResponsesRateLimitGate? {
        responsesClient.rateLimitGate
    }

    public func startSpeculativeResponse(
        _ text: String,
        attachedJPEG: Data? = nil
    ) async -> UUID? {
        let images = attachedJPEG.flatMap { $0.isEmpty ? nil : [ScreenImageAttachment(jpegData: $0)] } ?? []
        return await startSpeculativeResponse(text, attachedImages: images)
    }

    public func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment]
    ) async -> UUID? {
        await startSpeculativeResponse(
            text,
            attachedImages: attachedImages,
            utteranceID: nil,
            attempt: nil
        )
    }

    public func startSpeculativeResponse(
        _ text: String,
        attachedImages: [ScreenImageAttachment],
        utteranceID: String?,
        attempt: SpeculativeAttemptState?
    ) async -> UUID? {
        if attempt?.isCancelled == true { return nil }
        cancelAllPrewarmTasks()
        if !isConnected {
            await ensureChildHandlersWired()
            do {
                try await responsesClient.connect()
                isConnected = true
            } catch {
                return nil
            }
        }
        return await responsesClient.startSpeculativeResponse(
            text,
            attachedImages: attachedImages,
            utteranceID: utteranceID,
            attempt: attempt
        )
    }

    public func promoteSpeculativeResponse(id: UUID) async -> SpeculativePromotionResult {
        await responsesClient.promoteSpeculativeResponse(id: id)
    }

    public func abortSpeculativePromotion(id: UUID, responseGeneration: UInt64?) async {
        await responsesClient.abortSpeculativePromotion(id: id, responseGeneration: responseGeneration)
    }

    public func matchesSyncedPictureGeometry(
        pictureWidth: Int,
        pictureHeight: Int,
        displayPointsPerPixel: Double,
        cursorSpeedPreset: CursorSpeedPreset
    ) async -> Bool {
        if let syncedW = lastSyncedPictureWidth,
           let syncedH = lastSyncedPictureHeight,
           let syncedPPP = lastSyncedPointsPerPixel {
            return syncedW == pictureWidth
                && syncedH == pictureHeight
                && abs(syncedPPP - displayPointsPerPixel) < 0.01
                && lastSyncedCursorSpeedPreset == cursorSpeedPreset
        }
        return await responsesClient.matchesSyncedPictureGeometry(
            pictureWidth: pictureWidth,
            pictureHeight: pictureHeight,
            displayPointsPerPixel: displayPointsPerPixel,
            cursorSpeedPreset: cursorSpeedPreset
        )
    }

    public func discardSpeculativeResponse(id: UUID) async {
        await responsesClient.discardSpeculativeResponse(id: id)
    }

    public func cancelPromotedSpeculativeResponse(id: UUID) async {
        await responsesClient.cancelPromotedSpeculativeResponse(id: id)
    }

    public nonisolated func confirmPromotedSpeculativeAdoption(
        responseGeneration: UInt64,
        turn: Int,
        round: Int,
        callID: String
    ) {
        responsesClient.confirmPromotedSpeculativeAdoption(
            responseGeneration: responseGeneration,
            turn: turn,
            round: round,
            callID: callID
        )
    }

    public nonisolated func abortPromotedSpeculativeAdoption(responseGeneration: UInt64) {
        responsesClient.abortPromotedSpeculativeAdoption(responseGeneration: responseGeneration)
    }

    // MARK: - Introspection & Control

    public func currentReasoningEffort() async -> ResponsesReasoningEffort {
        await responsesClient.currentReasoningEffort()
    }

    public func currentUsageSummary() async -> ResponsesUsageTotals {
        await responsesClient.currentUsageSummary()
    }

    public nonisolated func consumeLastEndpointLatencyMs() -> Double? {
        switch lastEndpointLatencySlot.take() {
        case .value(let measured):
            return measured
        case .empty:
            return transcriptionClient.consumeLastEndpointLatencyMs()
        }
    }

    public nonisolated func lastSpeechStoppedUtteranceMetrics() -> SpeechUtteranceMetrics? {
        lastSpeechStoppedMetricsSlot.peek()
    }

    public nonisolated func lastSpeechStoppedItemID() -> String? {
        transcriptionClient.lastSpeechStoppedItemID()
    }

    public nonisolated func lastSpeechStoppedPartialTranscript(forUtteranceID utteranceID: String) -> String? {
        transcriptionClient.lastSpeechStoppedPartialTranscript(forUtteranceID: utteranceID)
    }

    public nonisolated var emitsPartialClauseTimelineTelemetry: Bool {
        transcriptionClient.emitsPartialClauseTimelineTelemetry
    }

    public func compactAfterCompletedTurn() async {
        await responsesClient.compactAfterCompletedTurn()
    }

    public func rollbackUncommittedZeroActionGeneration(expectedGeneration: UInt64?) async {
        await responsesClient.rollbackUncommittedZeroActionGeneration(expectedGeneration: expectedGeneration)
    }

    public func resetConversation(rotateCacheKey: Bool) async {
        resetPartialTranscriptState(clearSpeechActive: true)
        await responsesClient.setReasoningEffort(baseReasoningEffort)
        if let loader = memorySnapshotLoader {
            await responsesClient.resetConversationPreservingInstructions(rotateCacheKey: rotateCacheKey)
            let refreshed = loader()
            frozenMemorySnapshot = refreshed
            let updated = Self.makeSystemInstructions(
                config: config,
                cursorSpeedPreset: lastSyncedCursorSpeedPreset,
                pictureWidth: lastSyncedPictureWidth,
                pictureHeight: lastSyncedPictureHeight,
                displayPointsPerPixel: lastSyncedPointsPerPixel ?? 1.0,
                userCustomInstructions: userCustomInstructions,
                memorySnapshot: refreshed
            )
            await responsesClient.setInstructions(updated)
        } else {
            await responsesClient.resetConversation(rotateCacheKey: rotateCacheKey)
        }
    }

    public func currentFrozenMemorySnapshot() -> String? {
        frozenMemorySnapshot
    }

    internal func currentPartialTranscriptBuffer() -> StreamingPartialTranscriptBuffer {
        partialTranscriptBuffer
    }

    private func resetPartialTranscriptState(clearSpeechActive: Bool = false) {
        partialTranscriptBuffer.reset()
        activePartialItemID = nil
        if clearSpeechActive {
            isVoiceSpeechActive = false
            partialTelemetryUtteranceID = nil
        }
    }

    /// Guards against an interleaved older utterance's late `.completed`/`.error` wiping a newer
    /// utterance's in-progress `partialTranscriptBuffer`.
    private func shouldResetPartialBuffer(forFinishedItemID finishedItemID: String?) -> Bool {
        let normalizedFinished = (finishedItemID?.isEmpty == false) ? finishedItemID : nil
        if let activeID = activePartialItemID {
            guard let finishedID = normalizedFinished else {
                return !isVoiceSpeechActive
            }
            return finishedID == activeID
        }
        return !isVoiceSpeechActive
    }

    // MARK: - Event Bridging

    private func ensureChildHandlersWired() async {
        guard !childHandlersWired else { return }
        childHandlersWired = true

        var capturedContinuation: AsyncStream<ChildEvent>.Continuation?
        let stream = AsyncStream<ChildEvent> { continuation in
            capturedContinuation = continuation
        }
        guard let continuation = capturedContinuation else { return }
        self.childEventContinuation = continuation

        self.childEventPumpTask = Task { [weak self] in
            for await childEvent in stream {
                guard let self else { break }
                switch childEvent {
                case .transcription(let event, let telemetryUtteranceID):
                    await self.handleTranscriptionEvent(event, telemetryUtteranceID: telemetryUtteranceID)
                case .responses(let event, let generation):
                    await self.handleResponsesEvent(event, responseGeneration: generation)
                }
            }
        }

        await transcriptionClient.setContextualEventHandler { event, telemetryUtteranceID in
            continuation.yield(.transcription(event, telemetryUtteranceID: telemetryUtteranceID))
        }
        await responsesClient.setVersionedEventHandler { event, generation in
            continuation.yield(.responses(event, generation))
        }
    }

    private func handleTranscriptionEvent(
        _ event: AzureTranscriptionEvent,
        telemetryUtteranceID: String?
    ) async {
        switch event {
        case .connected(let model):
            let epoch = voiceConnectEpoch
            let activeVAD = await transcriptionClient.activeVADMode() ?? config.transcriptionVAD
            let clientConnected = await transcriptionClient.connected()
            guard voiceConnectEpoch == epoch, !voiceTranscriptionStopped, clientConnected else { return }
            isTranscriptionConnected = true
            telemetry.logEvent("transcription.connected", fields: [
                "model": model,
                "vad": activeVAD
            ])

        case .disconnected(let reason):
            let epoch = voiceConnectEpoch
            let clientConnected = await transcriptionClient.connected()
            guard voiceConnectEpoch == epoch,
                  transcriptionConnectTask == nil,
                  !clientConnected else { return }
            let wasVoiceConnected = isTranscriptionConnected
            isTranscriptionConnected = false
            voiceConnectEpoch &+= 1
            transcriptionConnectTask?.cancel()
            transcriptionConnectTask = nil
            pendingVoiceChunks.removeAll()
            resetPartialTranscriptState(clearSpeechActive: true)
            lastSpeechStoppedMetrics = nil
            lastSpeechStoppedMetricsSlot.clear()
            lastEndpointLatencySlot.clear()
            if wasVoiceConnected && isConnected {
                isConnected = false
                emitEvent(.disconnected(reason: "transcription: \(reason)"))
            }

        case .speechStarted:
            isVoiceSpeechActive = true
            partialTelemetryUtteranceID = telemetryUtteranceID
            resetPartialTranscriptState()
            lastSpeechStoppedMetricsSlot.clear()
            // Re-warm KV Cache (if idle > 240s before Turn 1) and pooled HTTP/2 socket silently while speaking.
            scheduleBackgroundPrewarm(
                includeConnectionPrewarm: true,
                connectionMaxIdleSeconds: 45,
                forceRestart: false
            )
            emitEvent(.speechStarted, telemetryUtteranceID: telemetryUtteranceID)

        case .speechStopped(let endpointLatencyMs, let metrics):
            isVoiceSpeechActive = false
            lastEndpointLatencySlot.store(endpointLatencyMs)
            lastSpeechStoppedMetrics = metrics.map { (uid: telemetryUtteranceID, metrics: $0) }
            lastSpeechStoppedMetricsSlot.store(metrics)
            emitEvent(.speechStopped, telemetryUtteranceID: telemetryUtteranceID)

        case .speechDiscarded(let reason):
            // A queued commit can fail after the next utterance has started.
            if telemetryUtteranceID == partialTelemetryUtteranceID {
                resetPartialTranscriptState(clearSpeechActive: true)
            }
            if let telemetryUtteranceID, lastSpeechStoppedMetrics?.uid == telemetryUtteranceID {
                lastSpeechStoppedMetrics = nil
                lastSpeechStoppedMetricsSlot.clear()
            }
            emitEvent(.speechDiscarded(reason: reason), telemetryUtteranceID: telemetryUtteranceID)

        case .intermediateHypothesis(let text, let itemID, let metrics):
            let (rawSanitizedText, fffdCount) = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(text)
            let sanitizedText: String
            if fffdCount > 0 {
                logTransportFFFDSanitized(
                    count: fffdCount,
                    stage: "transport_intermediate",
                    utteranceID: telemetryUtteranceID,
                    itemID: itemID ?? activePartialItemID
                )
                sanitizedText = rawSanitizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? ""
                    : rawSanitizedText
            } else {
                sanitizedText = rawSanitizedText
            }
            if let itemID, !itemID.isEmpty {
                if let active = activePartialItemID, active != itemID {
                    partialTranscriptBuffer.reset()
                }
                activePartialItemID = itemID
            }
            let combined = partialTranscriptBuffer.applyIntermediate(sanitizedText)
            emitEvent(
                .userTranscript(combined, isFinal: false, utteranceMetrics: metrics, itemID: itemID ?? activePartialItemID),
                telemetryUtteranceID: telemetryUtteranceID
            )

        case .delta(let text, let itemID, let metrics):
            let (sanitizedText, fffdCount) = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(text)
            if fffdCount > 0 {
                logTransportFFFDSanitized(
                    count: fffdCount,
                    stage: "transport_delta",
                    utteranceID: telemetryUtteranceID,
                    itemID: itemID ?? activePartialItemID
                )
            }
            guard !sanitizedText.isEmpty else { return }
            if let itemID, !itemID.isEmpty {
                if let active = activePartialItemID, active != itemID {
                    partialTranscriptBuffer.reset()
                }
                activePartialItemID = itemID
            }
            let combined = partialTranscriptBuffer.applyDelta(sanitizedText)
            emitEvent(
                .userTranscript(combined, isFinal: false, utteranceMetrics: metrics, itemID: itemID ?? activePartialItemID),
                telemetryUtteranceID: telemetryUtteranceID
            )

        case .stablePartial(let text, let itemID, let metrics):
            let (sanitizedText, fffdCount) = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(text)
            if fffdCount > 0 {
                logTransportFFFDSanitized(
                    count: fffdCount,
                    stage: "transport_stable_partial",
                    utteranceID: telemetryUtteranceID,
                    itemID: itemID ?? activePartialItemID
                )
            }
            let trimmedStable = sanitizedText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedStable.isEmpty else { return }
            if let itemID, !itemID.isEmpty {
                activePartialItemID = itemID
            }
            emitEvent(
                .stablePartialTranscript(trimmedStable, utteranceMetrics: metrics, itemID: itemID ?? activePartialItemID),
                telemetryUtteranceID: telemetryUtteranceID
            )

        case .completed(let itemID, let transcript, let metrics):
            let (sanitizedTranscript, fffdCount) = AzureTranscriptionClient.sanitizeTranscriptReplacementChars(transcript)
            if fffdCount > 0 {
                logTransportFFFDSanitized(
                    count: fffdCount,
                    stage: "transport_completed",
                    utteranceID: telemetryUtteranceID,
                    itemID: itemID.isEmpty ? nil : itemID
                )
            }
            let finalTranscript = fffdCount > 0
                ? sanitizedTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                : sanitizedTranscript
            if shouldResetPartialBuffer(forFinishedItemID: itemID) {
                resetPartialTranscriptState()
            }
            let matchingStop = lastSpeechStoppedMetrics?.uid == telemetryUtteranceID
            let resolvedMetrics = metrics ?? (matchingStop ? lastSpeechStoppedMetrics?.metrics : nil)
            // Without a UID, item-specific metrics may belong to an older completion.
            if matchingStop && (telemetryUtteranceID != nil || metrics == nil) {
                lastSpeechStoppedMetrics = nil
                lastSpeechStoppedMetricsSlot.clear()
            }
            let resolvedUtteranceID = transcriptionClient.resolveUtteranceID(forCompletedItemID: itemID)
            emitEvent(
                .userTranscript(
                    finalTranscript,
                    isFinal: true,
                    utteranceMetrics: resolvedMetrics,
                    itemID: resolvedUtteranceID
                ),
                telemetryUtteranceID: telemetryUtteranceID
            )

        case .commitTimedOut(let utteranceID, let itemID, let connectionGeneration, _):
            let finishedKey = (itemID?.isEmpty == false) ? itemID : utteranceID
            if shouldResetPartialBuffer(forFinishedItemID: finishedKey) {
                resetPartialTranscriptState()
                if telemetryUtteranceID == nil || lastSpeechStoppedMetrics?.uid == telemetryUtteranceID {
                    lastSpeechStoppedMetrics = nil
                    lastSpeechStoppedMetricsSlot.clear()
                }
            }
            emitEvent(
                .asrCommitTimedOut(
                    utteranceID: utteranceID,
                    itemID: itemID,
                    connectionGeneration: connectionGeneration
                ),
                telemetryUtteranceID: telemetryUtteranceID
            )

        case .error(let code, let message, let itemID):
            if shouldResetPartialBuffer(forFinishedItemID: itemID) {
                resetPartialTranscriptState()
            }
            if telemetryUtteranceID == nil || lastSpeechStoppedMetrics?.uid == telemetryUtteranceID {
                lastSpeechStoppedMetrics = nil
                lastSpeechStoppedMetricsSlot.clear()
            }
            let detail: String
            if let code, !code.isEmpty {
                detail = "[\(code)] \(message)"
            } else {
                detail = message
            }
            telemetry.logError(detail, context: "AzureTranscriptionClient")
            emitEvent(
                .error("\(RealtimeEvent.transcriptionErrorPrefix) \(detail)"),
                telemetryUtteranceID: telemetryUtteranceID
            )
        }
    }

    private func logTransportFFFDSanitized(
        count: Int,
        stage: String,
        utteranceID: String?,
        itemID: String?
    ) {
        guard count > 0 else { return }
        var fields: [String: Any] = [
            "count": count,
            "replacement_char_count": count,
            "stage": stage
        ]
        if let utteranceID, !utteranceID.isEmpty {
            fields["utterance_id"] = utteranceID
        }
        if let itemID, !itemID.isEmpty {
            fields["item_id"] = itemID
        }
        telemetry.logEvent("voice.asr_fffd_sanitized", fields: fields)
    }

    private func handleResponsesEvent(_ event: RealtimeEvent, responseGeneration: UInt64?) {
        switch event {
        case .connected:
            // Composite `connect()` emits the single unified `.connected` event.
            break

        case .disconnected(let reason):
            if isConnected {
                isConnected = false
                emitEvent(.disconnected(reason: reason))
            }

        case .error(let message):
            emitEvent(.error(message), responseGeneration: responseGeneration)

        case .responseDone:
            emitEvent(.responseDone, responseGeneration: responseGeneration)

        case .responseIncomplete:
            emitEvent(.responseIncomplete, responseGeneration: responseGeneration)

        case .responseTerminal(let metadata):
            emitEvent(.responseTerminal(metadata), responseGeneration: responseGeneration)

        case .speechStarted,
             .speechStopped,
             .speechDiscarded,
             .asrCommitTimedOut,
             .stablePartialTranscript,
             .userTranscript,
             .responseCreated,
             .assistantTextDelta,
             .assistantTextDone:
            emitEvent(event, responseGeneration: responseGeneration)
        }
    }
}
