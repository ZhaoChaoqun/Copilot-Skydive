import Foundation
import XCTest
@testable import CopilotSkydive

private final class StubSpeechActivityDetector: SpeechActivityDetector, @unchecked Sendable {
    let name = "stub_silero_vad"
    private let lock = NSLock()
    private var queuedProbabilities: [Float?]
    private(set) var callCount = 0
    private(set) var resetCount = 0

    init(probabilities: [Float?]) {
        self.queuedProbabilities = probabilities
    }

    func enqueue(_ probabilities: [Float?]) {
        lock.lock()
        defer { lock.unlock() }
        queuedProbabilities.append(contentsOf: probabilities)
    }

    func evaluate(
        pcm24kMono: Data,
        startThreshold: Float,
        stopThreshold: Float,
        isCurrentlySpeaking: Bool
    ) -> SpeechActivityEvaluation? {
        lock.lock()
        defer { lock.unlock() }
        callCount += 1
        guard !queuedProbabilities.isEmpty else {
            return SpeechActivityEvaluation(probability: 0.0, isSpeech: false, inferenceMs: 0.2, detectorName: name)
        }
        guard let prob = queuedProbabilities.removeFirst() else {
            return nil
        }
        let threshold = isCurrentlySpeaking ? stopThreshold : startThreshold
        return SpeechActivityEvaluation(
            probability: prob,
            isSpeech: prob >= threshold,
            inferenceMs: 0.2,
            detectorName: name
        )
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        resetCount += 1
    }
}

private final class StubAcousticTurnPredictor: AcousticTurnPredictor, @unchecked Sendable {
    func predictEndOfTurn(pcm24kMono: [Int16]) -> Double? {
        0.95
    }
}

private final class SyncEventBox: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [AzureTranscriptionEvent] = []
    private var outbound: [String] = []

    func recordEvent(_ event: AzureTranscriptionEvent) {
        lock.lock()
        defer { lock.unlock() }
        events.append(event)
    }

    func recordOutbound(_ payload: String) {
        lock.lock()
        defer { lock.unlock() }
        outbound.append(payload)
    }

    func snapshotEvents() -> [AzureTranscriptionEvent] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    func snapshotOutbound() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return outbound
    }
}

final class SileroVADAndIdleDormancyTests: XCTestCase {
    private func makePCMChunk(samples: Int = 960, amplitude: Int16 = 0, tagByte: UInt8? = nil) -> Data {
        var data = Data(count: samples * 2)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<samples {
                if amplitude == 0 {
                    ptr[i] = 0
                } else {
                    let phase = 2.0 * Double.pi * 440.0 * Double(i) / 24_000.0
                    ptr[i] = Int16(Double(amplitude) * sin(phase))
                }
            }
            if let tagByte, samples > 0 {
                ptr[0] = Int16(tagByte)
            }
        }
        return data
    }

    private func makeImpulseChunk(samples: Int = 960) -> Data {
        var data = Data(count: samples * 2)
        data.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<samples { ptr[i] = 0 }
            // Single sharp mechanical keyboard click spike
            ptr[120] = 28_000
            ptr[121] = -24_000
            ptr[122] = 12_000
        }
        return data
    }

    // MARK: - 1. Issue 1: Single-Syllable Short Utterance & Neural Noise Rejection

    func testNeuralVADCommitsShortSingleSyllableCommandWithoutDiscard() {
        // 2 silent pre-roll frames bypass CoreML via RMS pre-gate (zero stub pops).
        // 3 active 40ms frames = 120ms ("上" / "左"), followed by 15 trailing silence frames = 600ms
        // (all evaluated while isSpeaking == true; frame 16 after endpointing bypasses CoreML again).
        var probs: [Float?] = [0.85, 0.90, 0.78] // 120ms single-syllable command
        probs.append(contentsOf: Array(repeating: 0.05, count: 16)) // trailing silence

        let detector = StubSpeechActivityDetector(probabilities: probs)
        let vad = ClientEnergyVAD(configuration: .default, speechDetector: detector)

        let silent = makePCMChunk(amplitude: 0)
        let speech = makePCMChunk(amplitude: 4_000)

        // Pre-roll idle frames bypass CoreML inference cleanly while still rolling preRollBuffer
        XCTAssertFalse(vad.process(silent).didStartSpeech)
        XCTAssertFalse(vad.process(silent).didStartSpeech)
        XCTAssertEqual(vad.preRollCount, 2)
        XCTAssertEqual(detector.callCount, 0, "Idle silent frames below RMS pre-gate must skip CoreML evaluation")
        XCTAssertEqual(vad.neuralPreGateBypassCount, 2)

        // First neural-positive frame triggers immediately (neuralMinOnsetFrames == 1) with pre-roll attached
        let onset = vad.process(speech)
        XCTAssertTrue(onset.didStartSpeech)
        XCTAssertTrue(onset.isSpeaking)
        XCTAssertEqual(onset.chunksToSend.count, 3) // 2 pre-roll + 1 onset
        XCTAssertEqual(onset.speechProbability ?? -1, 0.85, accuracy: 0.001)

        // 2 more speech frames -> total 120ms (>= neuralMinSpeechMs 80ms, < legacy energy minSpeechMs 250ms)
        XCTAssertTrue(vad.process(speech).isSpeaking)
        XCTAssertTrue(vad.process(speech).isSpeaking)

        // Trailing silence commits cleanly instead of issuing `shouldClearBuffer`
        var committed = false
        var cleared = false
        for _ in 0..<16 {
            let d = vad.process(silent)
            if d.shouldCommit { committed = true }
            if d.shouldClearBuffer { cleared = true }
        }
        XCTAssertTrue(committed, "120ms single-syllable command must commit under neural VAD")
        XCTAssertFalse(cleared, "120ms single-syllable command must NOT be cleared as short noise")
        XCTAssertEqual(vad.neuralPreGateBypassCount, 3, "Frame 16 after endpointing must resume RMS pre-gate bypass")
    }

    func testNeuralVADRejectsLoudKeyboardNoiseAndFallsBackSafelyOnNil() {
        // Frame 1: loud audio but neural says 0.05 (keyboard slam) -> rejected!
        // Frame 2-3: neural returns nil -> gracefully falls back to energy VAD rules.
        let detector = StubSpeechActivityDetector(probabilities: [0.05, nil, nil])
        let vad = ClientEnergyVAD(configuration: .default, speechDetector: detector)

        let loudTone = makePCMChunk(amplitude: 16_000)

        let d1 = vad.process(loudTone)
        XCTAssertFalse(d1.isSpeechFrame)
        XCTAssertFalse(d1.didStartSpeech)
        XCTAssertFalse(d1.isSpeaking)

        // Fallback to energy VAD (minOnsetFrames = 2)
        let d2 = vad.process(loudTone)
        XCTAssertTrue(d2.isSpeechFrame)
        XCTAssertFalse(d2.didStartSpeech) // waiting for 2nd onset frame in energy fallback

        let d3 = vad.process(loudTone)
        XCTAssertTrue(d3.didStartSpeech)
        XCTAssertTrue(d3.isSpeaking)
    }

    // MARK: - 2. Real Silero VAD CoreML Model Inference

    func testRealSileroVADCoreMLModelLoadsAndClassifiesSilenceAndClickLow() throws {
        guard let url = SileroVADCoreMLDetector.resolveDefaultModelURL() else {
            throw XCTSkip("silero_vad.mlmodelc not installed on this machine")
        }

        let detector = try SileroVADCoreMLDetector(modelURL: url)
        let silent = makePCMChunk(samples: 960, amplitude: 0) // 40ms @ 24kHz -> 640 samples @ 16kHz (> 512)
        let click = makeImpulseChunk(samples: 960)

        // Feed 5 silence frames and verify probability remains very low
        for _ in 0..<5 {
            let eval = try XCTUnwrap(
                detector.evaluate(pcm24kMono: silent, startThreshold: 0.50, stopThreshold: 0.35, isCurrentlySpeaking: false)
            )
            XCTAssertLessThan(eval.probability, 0.15, "Pure silence should produce low Silero VAD probability")
            XCTAssertFalse(eval.isSpeech)
        }

        // Feed an isolated mechanical keyboard click transient
        let clickEval = try XCTUnwrap(
            detector.evaluate(pcm24kMono: click, startThreshold: 0.50, stopThreshold: 0.35, isCurrentlySpeaking: false)
        )
        XCTAssertLessThan(clickEval.probability, 0.50, "Isolated click impulse should not trigger Silero speech onset")

        // Verify odd chunk sizes stream cleanly without dropping samples or crashing, and reset() works
        let oddChunk = makePCMChunk(samples: 101, amplitude: 0)
        for _ in 0..<10 {
            XCTAssertNotNil(
                detector.evaluate(pcm24kMono: oddChunk, startThreshold: 0.50, stopThreshold: 0.35, isCurrentlySpeaking: false)
            )
        }
        detector.reset()
        let postReset = try XCTUnwrap(
            detector.evaluate(pcm24kMono: silent, startThreshold: 0.50, stopThreshold: 0.35, isCurrentlySpeaking: false)
        )
        XCTAssertLessThan(postReset.probability, 0.15)
    }

    // MARK: - 3. EnvConfig SKYDIVE_VOICE_PIPELINE & Dormancy Configuration

    func testVoicePipelineEnvConfigPresetsAndOverrides() {
        let defaultEnv = EnvConfig(values: [:])
        XCTAssertEqual(defaultEnv.voicePipeline, .localVAD)
        XCTAssertEqual(defaultEnv.transcriptionModel, "azure-streaming-asr")
        XCTAssertEqual(defaultEnv.transcriptionVAD, "client_energy")
        XCTAssertEqual(defaultEnv.transcriptionTurnDetectionMode, .clientEnergyVAD)
        XCTAssertEqual(defaultEnv.transcriptionIdleDormancySeconds, 300.0)
        XCTAssertEqual(AzureTranscriptionConfiguration().idleDormancySeconds, 300.0)
        XCTAssertEqual(AzureTranscriptionConfiguration().keepalivePingIntervalSeconds, 25.0)
        XCTAssertTrue(defaultEnv.sileroVADEnabled)

        let routeBEnv = EnvConfig(values: [
            "SKYDIVE_VOICE_PIPELINE": "azure_semantic_vad",
            "SKYDIVE_VAD_SILENCE_MS": "280",
            "SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "90"
        ])
        XCTAssertEqual(routeBEnv.voicePipeline, .azureSemanticVAD)
        XCTAssertEqual(routeBEnv.transcriptionModel, "azure-speech-streaming")
        XCTAssertEqual(routeBEnv.transcriptionVAD, "azure_semantic_vad")
        XCTAssertEqual(routeBEnv.transcriptionTurnDetectionMode, .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 280))
        XCTAssertEqual(routeBEnv.transcriptionIdleDormancySeconds, 90.0)

        let txConfigB = ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: routeBEnv)
        XCTAssertEqual(txConfigB.model, "azure-speech-streaming")
        XCTAssertEqual(txConfigB.turnDetectionMode, .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 280))
        XCTAssertEqual(txConfigB.idleDormancySeconds, 90.0)

        // Explicit overrides still take precedence over preset
        let overrideEnv = EnvConfig(values: [
            "SKYDIVE_VOICE_PIPELINE": "azure_semantic_vad",
            "SKYDIVE_TRANSCRIPTION_MODEL": "custom-asr-model",
            "SKYDIVE_TRANSCRIPTION_VAD": "manual",
            "SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "0",
            "SKYDIVE_SILERO_VAD": "0"
        ])
        XCTAssertEqual(overrideEnv.transcriptionModel, "custom-asr-model")
        XCTAssertEqual(overrideEnv.transcriptionVAD, "manual")
        XCTAssertEqual(overrideEnv.transcriptionTurnDetectionMode, .manualCommit)
        XCTAssertEqual(overrideEnv.transcriptionIdleDormancySeconds, 0.0)
        XCTAssertFalse(overrideEnv.sileroVADEnabled)
    }

    // MARK: - 4. Local Idle Auto-Dormancy (Route A & Route B)

    func testRouteALocalIdleTimeoutEntersDormantSilentlyAndWakesWithPreRoll() async {
        let box = SyncEventBox()
        let detector = StubSpeechActivityDetector(probabilities: [
            0.92 // waking speech onset (the 2 silent pre-roll frames bypass CoreML via RMS pre-gate)
        ])
        let config = AzureTranscriptionConfiguration(
            rawModel: "azure-streaming-asr",
            turnDetectionMode: .clientEnergyVAD,
            idleDormancySeconds: 0.12
        )
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: config,
            outboundSenderOverride: { payload in box.recordOutbound(payload) },
            speechDetector: detector
        )
        await client.setEventHandler { event in box.recordEvent(event) }

        // Complete initial handshake -> `.ready`
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s1"}}"#)
        let stateReady = await client.currentHandshakeState()
        XCTAssertEqual(stateReady, .ready)

        // Wait for local idle timeout (0.12s) -> proactively enters `.dormant` without `.error` or `.disconnected`
        try? await Task.sleep(nanoseconds: 250_000_000)
        let stateDormant = await client.currentHandshakeState()
        XCTAssertEqual(stateDormant, .dormant)
        let eventsBeforeWake = box.snapshotEvents()
        XCTAssertFalse(eventsBeforeWake.contains(where: {
            if case .error = $0 { return true }
            if case .disconnected = $0 { return true }
            return false
        }), "Local idle dormancy must not emit .error or .disconnected")

        // While dormant: 2 silent frames roll into preRollBuffer (stay dormant) with 0 CoreML evaluations
        let pre1 = makePCMChunk(amplitude: 0, tagByte: 11)
        let pre2 = makePCMChunk(amplitude: 0, tagByte: 22)
        let wake = makePCMChunk(amplitude: 5_000, tagByte: 33)
        await client.appendAudioPCM16(pre1)
        await client.appendAudioPCM16(pre2)
        let stillDormant = await client.currentHandshakeState()
        XCTAssertEqual(stillDormant, .dormant)
        XCTAssertEqual(detector.callCount, 0, "Dormant silence must bypass Silero CoreML inference")

        // Speech onset wakes immediately on frame 1 and buffers preRoll + wake frame
        await client.appendAudioPCM16(wake)
        XCTAssertEqual(detector.callCount, 1)
        let wakingState = await client.currentHandshakeState()
        XCTAssertEqual(wakingState, .awaitingSessionCreated)

        // Complete reconnect handshake -> all 3 chunks (pre1, pre2, wake) flush in exact FIFO order
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s2"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s2"}}"#)

        let audioPayloads = extractAppendedAudioChunks(from: box.snapshotOutbound())
        XCTAssertEqual(audioPayloads, [pre1, pre2, wake])
    }

    func testRouteBServerVADRetainsSileroPreRollDormantWakeAndIdleDormancy() async {
        let box = SyncEventBox()
        let detector = StubSpeechActivityDetector(probabilities: [
            0.03, // loud dormant keyboard click rejected by Silero (silent ready/dormant frames bypass CoreML)
            0.88  // dormant speech onset -> wakes with preRoll + wake chunk!
        ])
        let config = AzureTranscriptionConfiguration(
            rawModel: "azure-speech-streaming",
            turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200),
            idleDormancySeconds: 0.12
        )
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: config,
            outboundSenderOverride: { payload in box.recordOutbound(payload) },
            speechDetector: detector
        )
        await client.setEventHandler { event in box.recordEvent(event) }

        // Complete initial handshake -> `.ready`
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"b1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"b1"}}"#)

        // During `.ready`, Route B streams audio straight to Azure without blocking (silent standby bypasses CoreML)
        let readyFrame = makePCMChunk(amplitude: 0, tagByte: 1)
        await client.appendAudioPCM16(readyFrame)
        XCTAssertEqual(extractAppendedAudioChunks(from: box.snapshotOutbound()), [readyFrame])
        XCTAssertEqual(detector.callCount, 0)

        // Wait for local idle timeout -> Route B enters `.dormant` silently!
        try? await Task.sleep(nanoseconds: 250_000_000)
        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)

        // While `.dormant`: silence bypasses CoreML; loud keyboard click invokes Silero (prob 0.03 -> rejected)
        let dormPre1 = makePCMChunk(amplitude: 0, tagByte: 2)
        let dormClick = makePCMChunk(amplitude: 16_000, tagByte: 3)
        await client.appendAudioPCM16(dormPre1)
        XCTAssertEqual(detector.callCount, 0)
        await client.appendAudioPCM16(dormClick)
        XCTAssertEqual(detector.callCount, 1)
        let stillDormant = await client.currentHandshakeState()
        XCTAssertEqual(stillDormant, .dormant)

        // Speech onset (Silero prob 0.88) triggers reconnect and flushes readyFrame + dormPre1 + dormClick + wakeFrame!
        let wakeFrame = makePCMChunk(amplitude: 6_000, tagByte: 4)
        let inFlightFrame = makePCMChunk(amplitude: 6_000, tagByte: 5)
        await client.appendAudioPCM16(wakeFrame)
        XCTAssertEqual(detector.callCount, 2)
        let wakingState = await client.currentHandshakeState()
        XCTAssertEqual(wakingState, .awaitingSessionCreated)

        // Additional frame arriving while reconnect handshake is in flight is buffered in FIFO order
        await client.appendAudioPCM16(inFlightFrame)

        // Finish reconnect handshake
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"b2"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"b2"}}"#)

        // Expected chunks sent across both sessions:
        // Session 1: [readyFrame]
        // Session 2: [readyFrame (from preRoll), dormPre1, dormClick, wakeFrame, inFlightFrame]
        let allSent = extractAppendedAudioChunks(from: box.snapshotOutbound())
        XCTAssertEqual(allSent.first, readyFrame)
        XCTAssertEqual(Array(allSent.suffix(4)), [dormPre1, dormClick, wakeFrame, inFlightFrame])
    }

    func testDisabledIdleDormancyStaysReady() async {
        let config = AzureTranscriptionConfiguration(
            rawModel: "azure-streaming-asr",
            turnDetectionMode: .clientEnergyVAD,
            idleDormancySeconds: 0.0
        )
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: config,
            outboundSenderOverride: { _ in }
        )
        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"s1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"s1"}}"#)

        try? await Task.sleep(nanoseconds: 180_000_000)
        let state = await client.currentHandshakeState()
        XCTAssertEqual(state, .ready)
    }

    // MARK: - 5. Accurate VAD Telemetry Tagging (Silero VAD vs Energy Fallback)

    func testActiveVADModeTagAccuracyAcrossSileroSmartTurnAndFallbackModes() async {
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .clientEnergyVAD, hasSpeechDetector: true, hasTurnPredictor: false),
            "silero_vad"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .clientEnergyVAD, hasSpeechDetector: true, hasTurnPredictor: true),
            "silero_vad+smart_turn"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .clientEnergyVAD, hasSpeechDetector: false, hasTurnPredictor: false),
            "client_energy"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .clientEnergyVAD, hasSpeechDetector: false, hasTurnPredictor: true),
            "client_energy+smart_turn"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200), hasSpeechDetector: true, hasTurnPredictor: false),
            "azure_semantic_vad"
        )
        XCTAssertEqual(
            AzureTranscriptionClient.resolveVADTag(turnDetectionMode: .manualCommit, hasSpeechDetector: true, hasTurnPredictor: true),
            "manual"
        )

        let sileroOnly = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(turnDetectionMode: .clientEnergyVAD),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            speechDetector: StubSpeechActivityDetector(probabilities: [])
        )
        let sileroOnlyEnabled = await sileroOnly.sileroVADEnabled()
        let sileroOnlySmartTurn = await sileroOnly.smartTurnEnabled()
        let sileroOnlyTag = await sileroOnly.activeVADMode()
        XCTAssertTrue(sileroOnlyEnabled)
        XCTAssertFalse(sileroOnlySmartTurn)
        XCTAssertEqual(sileroOnlyTag, "silero_vad")

        let sileroAndSmartTurn = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(turnDetectionMode: .clientEnergyVAD),
            outboundSenderOverride: { _ in },
            turnPredictor: StubAcousticTurnPredictor(),
            speechDetector: StubSpeechActivityDetector(probabilities: [])
        )
        let sileroSmartTurnTag = await sileroAndSmartTurn.activeVADMode()
        XCTAssertEqual(sileroSmartTurnTag, "silero_vad+smart_turn")

        let energyFallback = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(turnDetectionMode: .clientEnergyVAD),
            outboundSenderOverride: { _ in },
            useDefaultTurnPredictor: false,
            useDefaultSpeechDetector: false
        )
        let fallbackSileroEnabled = await energyFallback.sileroVADEnabled()
        let fallbackTag = await energyFallback.activeVADMode()
        XCTAssertFalse(fallbackSileroEnabled)
        XCTAssertEqual(fallbackTag, "client_energy")

        let serverVADWithStandbySilero = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: AzureTranscriptionConfiguration(
                rawModel: "azure-speech-streaming",
                turnDetectionMode: .serverVAD(type: "azure_semantic_vad", silenceDurationMs: 200)
            ),
            outboundSenderOverride: { _ in },
            speechDetector: StubSpeechActivityDetector(probabilities: [])
        )
        let serverVADTag = await serverVADWithStandbySilero.activeVADMode()
        XCTAssertEqual(serverVADTag, "azure_semantic_vad")
    }

    func testTranscriptionConnectedTelemetryReportsSileroVADAndEnergyFallbackAccurately() async throws {
        try await assertTranscriptionConnectedVADTag(
            envValues: [
                "AZURE_OPENAI_ENDPOINT": "https://demo-vad.cognitiveservices.azure.com",
                "AZURE_OPENAI_API_KEY": "mock-key"
            ],
            speechDetector: StubSpeechActivityDetector(probabilities: []),
            turnPredictor: nil,
            expectedVAD: "silero_vad",
            expectedModel: "azure-streaming-asr"
        )

        try await assertTranscriptionConnectedVADTag(
            envValues: [
                "AZURE_OPENAI_ENDPOINT": "https://demo-vad.cognitiveservices.azure.com",
                "AZURE_OPENAI_API_KEY": "mock-key"
            ],
            speechDetector: StubSpeechActivityDetector(probabilities: []),
            turnPredictor: StubAcousticTurnPredictor(),
            expectedVAD: "silero_vad+smart_turn",
            expectedModel: "azure-streaming-asr"
        )

        try await assertTranscriptionConnectedVADTag(
            envValues: [
                "AZURE_OPENAI_ENDPOINT": "https://demo-vad.cognitiveservices.azure.com",
                "AZURE_OPENAI_API_KEY": "mock-key"
            ],
            speechDetector: nil,
            turnPredictor: nil,
            expectedVAD: "client_energy",
            expectedModel: "azure-streaming-asr"
        )

        try await assertTranscriptionConnectedVADTag(
            envValues: [
                "AZURE_OPENAI_ENDPOINT": "https://demo-vad.cognitiveservices.azure.com",
                "AZURE_OPENAI_API_KEY": "mock-key",
                "SKYDIVE_VOICE_PIPELINE": "azure_semantic_vad"
            ],
            speechDetector: StubSpeechActivityDetector(probabilities: []),
            turnPredictor: nil,
            expectedVAD: "azure_semantic_vad",
            expectedModel: "azure-speech-streaming"
        )
    }

    private func assertTranscriptionConnectedVADTag(
        envValues: [String: String],
        speechDetector: (any SpeechActivityDetector)?,
        turnPredictor: (any AcousticTurnPredictor)?,
        expectedVAD: String,
        expectedModel: String
    ) async throws {
        let eventsURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-vad-telemetry-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: eventsURL) }

        let env = EnvConfig(values: envValues)
        let telemetry = TelemetryLogger(
            config: env,
            enabledOverride: true,
            keepTextOverride: true,
            saveScreenshotsOverride: false,
            eventsFileURL: eventsURL
        )
        let txClient = AzureTranscriptionClient(
            config: env,
            configuration: ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: env),
            outboundSenderOverride: { _ in },
            turnPredictor: turnPredictor,
            useDefaultTurnPredictor: false,
            speechDetector: speechDetector,
            useDefaultSpeechDetector: false,
            telemetry: telemetry
        )
        let responsesClient = ResponsesClient(
            config: env,
            telemetry: telemetry,
            headersProviderOverride: { ["api-key": "mock-key"] },
            streamExecutorOverride: { _ in
                let stream = AsyncThrowingStream<Data, Error> { $0.finish() }
                return ResponsesHTTPStreamResponse(statusCode: 200, chunks: stream)
            }
        )
        let transport = ResponsesVoiceDirectTransport(
            config: env,
            telemetry: telemetry,
            transcriptionClient: txClient,
            responsesClient: responsesClient
        )

        await transport.setEventHandler { _ in }
        await txClient.handleServerEventJSON(#"{"type":"session.created","session":{"id":"sess_vad"}}"#)
        await txClient.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"sess_vad"}}"#)

        // Allow childEventPumpTask to process the bridged `.connected` event and flush telemetry
        for _ in 0..<25 {
            if await transport.isVoiceTranscriptionConnected() { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        telemetry.flush()

        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        let records: [[String: Any]] = raw
            .split(separator: "\n")
            .compactMap { line in
                guard let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
                return obj
            }

        let connectedEvent = try XCTUnwrap(
            records.first(where: { ($0["name"] as? String) == "transcription.connected" }),
            "Expected transcription.connected telemetry event for vad=\(expectedVAD)"
        )
        XCTAssertEqual(connectedEvent["vad"] as? String, expectedVAD)
        XCTAssertEqual(connectedEvent["model"] as? String, expectedModel)

        await transport.disconnect()
    }

    // MARK: - 6. Issue #22: Cheap RMS Pre-Gate Before Silero VAD CoreML & Dormancy Handler

    func testSileroRMSPreGateDecisionBoundaryAndBypassWhileIdle() {
        let threshold = ClientEnergyVAD.Configuration.defaultSileroRMSPreGateThreshold
        XCTAssertEqual(threshold, 0.004, accuracy: 1e-6)

        // Pure decision helper across boundary values
        XCTAssertFalse(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.0, isSpeaking: false))
        XCTAssertFalse(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.0039, isSpeaking: false))
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.004, isSpeaking: false))
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.05, isSpeaking: false))
        // While already speaking or inside a pending onset streak, even 0.0 RMS runs Silero
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.0, isSpeaking: true))
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.001, isSpeaking: true))
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.0, isSpeaking: false, hasPendingOnset: true))
        // Threshold <= 0 disables pre-gate completely
        XCTAssertTrue(ClientEnergyVAD.shouldRunNeuralSpeechDetector(rms: 0.0, isSpeaking: false, preGateThreshold: 0.0))

        // End-to-end ClientEnergyVAD:
        // 1) Near-zero room silence (rms ~= 0.0021 < 0.004) while !isSpeaking bypasses CoreML completely,
        //    still rolling preRollBuffer and tracking noise floor.
        let detector = StubSpeechActivityDetector(probabilities: [
            0.91, // Frame 1 of speech onset -> immediate wake
            0.40, // Quiet inter-word pause while isSpeaking == true (>= stopThreshold 0.35 -> speech continues!)
            0.10, 0.08, 0.05 // Trailing silence (3 * 40ms = 120ms >= silenceDurationMs 120ms -> commits)
        ])
        let cfg = ClientEnergyVAD.Configuration(
            silenceDurationMs: 120,
            preRollChunks: 3,
            neuralMinSpeechMs: 80,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: 0.004
        )
        let vad = ClientEnergyVAD(configuration: cfg, speechDetector: detector)

        let roomSilence = makePCMChunk(amplitude: 100) // rms ~= 0.00216 < 0.004
        let speechFrame = makePCMChunk(amplitude: 3_000) // rms ~= 0.0647 >= 0.004
        let quietPause = makePCMChunk(amplitude: 40) // rms ~= 0.00086 < 0.004

        for _ in 0..<10 {
            let d = vad.process(roomSilence)
            XCTAssertFalse(d.isSpeechFrame)
            XCTAssertFalse(d.didStartSpeech)
            XCTAssertFalse(d.isSpeaking)
            XCTAssertEqual(d.speechProbability, 0.0)
        }
        XCTAssertEqual(detector.callCount, 0, "10 silent frames below RMS pre-gate must make 0 CoreML calls")
        XCTAssertEqual(vad.neuralPreGateBypassCount, 10)
        XCTAssertEqual(vad.preRollCount, 3)
        XCTAssertGreaterThan(vad.noiseFloorRMS, 0.0, "Bypassed silent frames must still update ambient noise floor")

        // 2) First speech-level frame invokes Silero immediately on frame 1 (zero latency penalty)
        let onset = vad.process(speechFrame)
        XCTAssertEqual(detector.callCount, 1)
        XCTAssertTrue(onset.didStartSpeech)
        XCTAssertTrue(onset.isSpeaking)
        XCTAssertEqual(onset.chunksToSend.count, 4) // 3 pre-roll + 1 onset
        XCTAssertEqual(onset.speechProbability ?? -1, 0.91, accuracy: 0.001)

        // 3) Quiet inter-word pause frame (rms < 0.004) while isSpeaking == true MUST still invoke Silero
        let pauseDecision = vad.process(quietPause)
        XCTAssertEqual(detector.callCount, 2, "Quiet pause during active speech must still evaluate Silero")
        XCTAssertEqual(vad.neuralPreGateBypassCount, 10)
        XCTAssertTrue(pauseDecision.isSpeechFrame, "Hysteresis stopThreshold (0.35) must apply during active speech")
        XCTAssertTrue(pauseDecision.isSpeaking)

        // 4) Trailing silence frames while isSpeaking == true also invoke Silero until endpointing completes
        XCTAssertFalse(vad.process(quietPause).shouldCommit)
        XCTAssertFalse(vad.process(quietPause).shouldCommit)
        let endDecision = vad.process(quietPause)
        XCTAssertTrue(endDecision.didEndSpeech)
        XCTAssertTrue(endDecision.shouldCommit)
        XCTAssertFalse(endDecision.isSpeaking)
        XCTAssertEqual(detector.callCount, 5)

        // 5) Immediately after endpointing (isSpeaking == false), silent frames resume bypassing CoreML
        let postEndSilent = vad.process(roomSilence)
        XCTAssertFalse(postEndSilent.isSpeaking)
        XCTAssertEqual(detector.callCount, 5, "Silent frames after turn end must immediately resume pre-gate bypass")
        XCTAssertEqual(vad.neuralPreGateBypassCount, 11)
    }

    func testDormancyHandlerNotifiesEnterAndWakeTransitionsWithoutEmittingProtocolEvents() async {
        final class DormancyRecorder: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [Bool] = []

            func record(_ value: Bool) {
                lock.lock()
                defer { lock.unlock() }
                values.append(value)
            }

            func snapshot() -> [Bool] {
                lock.lock()
                defer { lock.unlock() }
                return values
            }
        }

        let box = SyncEventBox()
        let recorder = DormancyRecorder()
        let detector = StubSpeechActivityDetector(probabilities: [0.95])
        let config = AzureTranscriptionConfiguration(
            rawModel: "azure-streaming-asr",
            turnDetectionMode: .clientEnergyVAD,
            idleDormancySeconds: 0.08
        )
        let client = AzureTranscriptionClient(
            config: EnvConfig(values: [:]),
            configuration: config,
            outboundSenderOverride: { payload in box.recordOutbound(payload) },
            speechDetector: detector
        )
        await client.setEventHandler { event in box.recordEvent(event) }
        await client.setDormancyHandler { dormant in recorder.record(dormant) }

        await client.handleServerEventJSON(#"{"type":"session.created","session":{"id":"d1"}}"#)
        await client.handleServerEventJSON(#"{"type":"session.updated","session":{"id":"d1"}}"#)

        try? await Task.sleep(nanoseconds: 180_000_000)
        let dormantState = await client.currentHandshakeState()
        XCTAssertEqual(dormantState, .dormant)
        XCTAssertEqual(recorder.snapshot(), [false, true])

        // Wake via speech frame -> notifies dormancy = false immediately
        await client.appendAudioPCM16(makePCMChunk(amplitude: 5_000))
        XCTAssertEqual(recorder.snapshot(), [false, true, false])
    }

    func testSileroPreGateResetsStatefulDetectorOnceOnIdleTransitionAndNotPerSilentFrame() {
        let detector = StubSpeechActivityDetector(probabilities: [
            0.05, // loud non-speech evaluated in Route A process -> marks detector dirty
            0.92, // next speech onset after idle reset -> wakes immediately on clean state
            0.10, // trailing silence commits (40ms silenceDurationMs)
            0.04, // Route B observeStandbyFrame loud non-speech -> marks detector dirty
            0.03, // Route B evaluateDormantWakeFrame loud non-speech -> marks detector dirty
            0.90  // Route B evaluateDormantWakeFrame speech onset -> wakes cleanly
        ])
        let cfg = ClientEnergyVAD.Configuration(
            silenceDurationMs: 40,
            preRollChunks: 2,
            neuralMinSpeechMs: 40,
            neuralMinOnsetFrames: 1,
            sileroRMSPreGateThreshold: 0.004
        )
        let vad = ClientEnergyVAD(configuration: cfg, speechDetector: detector)

        let silent = makePCMChunk(amplitude: 60) // rms ~= 0.00129 < 0.004
        let loud = makePCMChunk(amplitude: 4_000) // rms ~= 0.0863 >= 0.004

        // 1) Initial idle silence before any evaluation: detector is clean -> 0 resets, 0 evaluations
        for _ in 0..<4 {
            _ = vad.process(silent)
        }
        XCTAssertEqual(detector.callCount, 0)
        XCTAssertEqual(detector.resetCount, 0, "Clean detector must not be reset before any evaluation")

        // 2) Evaluated loud non-speech frame marks detector dirty; entering idle silence resets ONCE
        _ = vad.process(loud)
        XCTAssertEqual(detector.callCount, 1)
        XCTAssertEqual(detector.resetCount, 0)

        for _ in 0..<5 {
            _ = vad.process(silent)
        }
        XCTAssertEqual(detector.callCount, 1, "Consecutive silent frames must remain bypassed")
        XCTAssertEqual(detector.resetCount, 1, "Stateful detector must reset exactly ONCE when entering idle pre-gate bypass")

        // 3) Next speech utterance runs cleanly on fresh detector state, then post-turn idle resets ONCE again
        let onset = vad.process(loud)
        XCTAssertTrue(onset.didStartSpeech)
        XCTAssertEqual(detector.callCount, 2)
        XCTAssertEqual(detector.resetCount, 1)

        // Trailing silence while isSpeaking == true evaluates Silero and commits turn
        let endTurn = vad.process(silent)
        XCTAssertTrue(endTurn.shouldCommit)
        XCTAssertFalse(endTurn.isSpeaking)
        XCTAssertEqual(detector.callCount, 3)
        XCTAssertEqual(detector.resetCount, 1)

        // Entering post-turn idle silence resets dirty detector ONCE (not per silent frame)
        for _ in 0..<4 {
            _ = vad.process(silent)
        }
        XCTAssertEqual(detector.callCount, 3)
        XCTAssertEqual(detector.resetCount, 2)

        // 4) Route B standby & dormant wake paths also reset dirty detector exactly once on silent transition
        XCTAssertFalse(vad.observeStandbyFrame(loud))
        XCTAssertEqual(detector.callCount, 4)
        XCTAssertEqual(detector.resetCount, 2)
        XCTAssertFalse(vad.observeStandbyFrame(silent))
        XCTAssertFalse(vad.observeStandbyFrame(silent))
        XCTAssertEqual(detector.resetCount, 3)

        XCTAssertNil(vad.evaluateDormantWakeFrame(loud))
        XCTAssertEqual(detector.callCount, 5)
        XCTAssertEqual(detector.resetCount, 3)
        XCTAssertNil(vad.evaluateDormantWakeFrame(silent))
        XCTAssertNil(vad.evaluateDormantWakeFrame(silent))
        XCTAssertEqual(detector.resetCount, 4)

        let wakeChunks = vad.evaluateDormantWakeFrame(loud)
        XCTAssertNotNil(wakeChunks)
        XCTAssertEqual(detector.callCount, 6)
        XCTAssertEqual(detector.resetCount, 4)
    }

    // MARK: - Helper

    private func extractAppendedAudioChunks(from outboundJSONs: [String]) -> [Data] {
        var result: [Data] = []
        for raw in outboundJSONs {
            guard let data = raw.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["type"] as? String == "input_audio_buffer.append",
                  let b64 = json["audio"] as? String,
                  let pcm = Data(base64Encoded: b64) else {
                continue
            }
            result.append(pcm)
        }
        return result
    }
}
