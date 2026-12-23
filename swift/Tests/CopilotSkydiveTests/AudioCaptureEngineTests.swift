import AVFoundation
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

private actor CaptureAudioMockTransport: RealtimeTransport {
    var userTexts: [(text: String, hasJPEG: Bool)] = []
    private var eventHandler: (@Sendable (RealtimeEvent) -> Void)?

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        eventHandler = handler
    }

    func connect() async throws {}
    func disconnect() async {}
    func connected() async -> Bool { true }
    func appendAudioPCM16(_ pcmData: Data) async {}
    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append((text, attachedJPEG != nil))
    }
    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
    func createResponse() async throws {}
    func cancelResponse() async {}
}

private func extractWireResultJSON(from wireMessage: String) -> String? {
    for line in wireMessage.split(separator: "\n", omittingEmptySubsequences: true) {
        if let arrow = line.range(of: " -> ") {
            return String(line[arrow.upperBound...])
        }
    }
    return nil
}

final class AudioCaptureEngineTests: XCTestCase {

    // MARK: - Capture-only AudioCaptureEngine (No VPIO, No TTS Playback)

    func testChunkBytesIs40msAt24kHzMonoPCM16AndEmits40msSlices() throws {
        XCTAssertEqual(AudioCaptureEngine.targetSampleRate, 24_000.0)
        XCTAssertEqual(AudioCaptureEngine.chunkBytes, 1_920, "40 ms @ 24 kHz mono PCM16 must equal 960 * 2 = 1920 bytes")

        let engine = AudioCaptureEngine()
        var emittedChunks: [Data] = []
        engine.onPCMChunk = { chunk in
            emittedChunks.append(chunk)
        }

        let monoFmt = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        let converter = try AudioCaptureEngine.makeCaptureConverter(from: monoFmt)
        // Feed 100 ms (2400 samples @ 24 kHz) -> must immediately emit two 40 ms (1920 B) chunks.
        let frames: AVAudioFrameCount = 2_400
        let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames))
        buf.frameLength = frames
        let ptr = try XCTUnwrap(buf.floatChannelData?[0])
        for i in 0..<Int(frames) {
            ptr[i] = 0.2 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 24_000.0)
        }
        engine.processInputBuffer(buf, captureConverter: converter)

        XCTAssertEqual(emittedChunks.count, 2, "100 ms input should emit two 40 ms chunks")
        XCTAssertTrue(emittedChunks.allSatisfy { $0.count == 1_920 })
    }

    func testCaptureOnlyAudioEngineInitialMuteAndDiagnosticsState() {
        let engine = AudioCaptureEngine()
        let initial = engine.diagnostics()
        XCTAssertFalse(initial.isRunning)
        XCTAssertFalse(initial.isMuted)
        XCTAssertEqual(initial.configChangeRecoveryCount, 0)

        var lastLevel: (Float, Float)?
        engine.onAudioLevel = { rms, peak in
            lastLevel = (rms, peak)
        }

        engine.setMuted(true)
        XCTAssertTrue(engine.muted)
        XCTAssertTrue(engine.diagnostics().isMuted)
        XCTAssertEqual(lastLevel?.0, 0)
        XCTAssertEqual(lastLevel?.1, 0)

        engine.setMuted(false)
        XCTAssertFalse(engine.muted)
        XCTAssertFalse(engine.diagnostics().isMuted)

        engine.stop()
        XCTAssertFalse(engine.running)
    }

    func testMultiChannelDeinterleavedAndInterleavedFloat32ConvertToNonZero24kHzMonoPCM16() throws {
        // 1. 9-channel deinterleaved 48 kHz Float32 (regression guard for multi-channel mic hardware)
        let layout9ch = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9))
        let format9ch = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 48_000,
            interleaved: false,
            channelLayout: layout9ch
        )
        let converter9ch = try AudioCaptureEngine.makeCaptureConverter(from: format9ch)
        XCTAssertTrue(converter9ch.extractsChannel0MonoFloat32)

        let frames9: AVAudioFrameCount = 1_680 // 35 ms @ 48 kHz
        let buf9 = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format9ch, frameCapacity: frames9))
        buf9.frameLength = frames9
        let ch9 = try XCTUnwrap(buf9.floatChannelData)
        for i in 0..<Int(frames9) {
            ch9[0][i] = 0.25 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
            for c in 1..<9 { ch9[c][i] = 0.0 }
        }
        let pcm9 = try XCTUnwrap(AudioCaptureEngine.convertCaptureBufferToPCM16(buf9, using: converter9ch))
        let peak9 = AudioCaptureEngine.maxAbsPCM16(pcm9)
        XCTAssertGreaterThan(peak9, 4_000, "Multi-channel ch0 speech must convert to non-zero 24 kHz mono PCM16")
        XCTAssertEqual(pcm9.count / 2, 840, accuracy: 24)

        // 2. 2-channel interleaved 48 kHz Float32
        let stereoInterleaved = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true)
        )
        let stereoConv = try AudioCaptureEngine.makeCaptureConverter(from: stereoInterleaved)
        XCTAssertTrue(stereoConv.extractsChannel0MonoFloat32)

        let stereoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: stereoInterleaved, frameCapacity: frames9))
        stereoBuf.frameLength = frames9
        let ptr = try XCTUnwrap(stereoBuf.audioBufferList.pointee.mBuffers.mData?.assumingMemoryBound(to: Float.self))
        for i in 0..<Int(frames9) {
            ptr[i * 2] = 0.25 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
            ptr[i * 2 + 1] = 0.0
        }
        let stereoPCM = try XCTUnwrap(AudioCaptureEngine.convertCaptureBufferToPCM16(stereoBuf, using: stereoConv))
        XCTAssertGreaterThan(AudioCaptureEngine.maxAbsPCM16(stereoPCM), 4_000)

        // 3. 1-channel mono 48 kHz Float32 (direct converter path)
        let monoFmt = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        let monoConv = try AudioCaptureEngine.makeCaptureConverter(from: monoFmt)
        XCTAssertFalse(monoConv.extractsChannel0MonoFloat32)

        let monoBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames9))
        monoBuf.frameLength = frames9
        let monoData = try XCTUnwrap(monoBuf.floatChannelData?[0])
        for i in 0..<Int(frames9) {
            monoData[i] = 0.3 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
        }
        let monoPCM = try XCTUnwrap(AudioCaptureEngine.convertCaptureBufferToPCM16(monoBuf, using: monoConv))
        XCTAssertGreaterThan(AudioCaptureEngine.maxAbsPCM16(monoPCM), 5_000)
    }

    func testSilenceOutputWatchdogTriggersOneShotWarningAfter20ConsecutiveZeroPCMBuffers() {
        var watchdog = AudioZeroPCMWatchdog()
        for _ in 0..<19 {
            XCTAssertFalse(watchdog.observe(isMuted: false, inputRMS: 0.05, outputPCM16Peak: 0))
        }
        XCTAssertTrue(watchdog.observe(isMuted: false, inputRMS: 0.05, outputPCM16Peak: 0))
        // One-shot: subsequent zero buffers do not spam warnings
        XCTAssertFalse(watchdog.observe(isMuted: false, inputRMS: 0.05, outputPCM16Peak: 0))
        // Muting resets consecutive count
        XCTAssertFalse(watchdog.observe(isMuted: true, inputRMS: 0.05, outputPCM16Peak: 0))
        XCTAssertEqual(watchdog.consecutiveZeroPCMCount, 0)
    }

    @MainActor
    func testDesktopSessionAlwaysSelectsResponsesVoiceDirectTransport() {
        let responsesCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let responsesTransport = DesktopSession.makeDefaultTransport(
            config: responsesCfg,
            auth: AuthProvider(config: responsesCfg),
            telemetry: TelemetryLogger(config: responsesCfg, enabledOverride: false)
        )
        XCTAssertTrue(responsesTransport is ResponsesVoiceDirectTransport)

        let defaultCfg = EnvConfig(values: [:])
        let defaultTransport = DesktopSession.makeDefaultTransport(
            config: defaultCfg,
            auth: AuthProvider(config: defaultCfg),
            telemetry: TelemetryLogger(config: defaultCfg, enabledOverride: false)
        )
        XCTAssertTrue(defaultTransport is ResponsesVoiceDirectTransport)
    }

    // MARK: - Canonical 32-Command Protocol Rejects Deprecated Extension Verbs

    @MainActor
    func testDesktopSessionRejectsDeprecatedOpenAppVerbWithErrorFeedback() async throws {
        let transport = CaptureAudioMockTransport()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cg = try XCTUnwrap(ctx.makeImage())
        let frame = CapturedFrame(
            cgImage: cg,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: DisplayGeometry(displayID: 1, originX: 0, originY: 0, screenWidth: 1280, screenHeight: 720, imageWidth: 32, imageHeight: 32),
            thumbnail: [UInt8](repeating: 100, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )

        let session = DesktopSession(
            state: AppState(),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("Google Chrome", "com.google.Chrome", 2001) }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Outlook\"\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !(await transport.userTexts).isEmpty && !session.isCommandRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.userTexts
        XCTAssertEqual(outputs.count, 1)
        XCTAssertTrue(outputs[0].text.contains("open_app"), "Deprecated extension verb must trigger structured error feedback")
    }

    func testVisualLevelLinearRMSFloorGatesRoomNoiseAndDecaysCleanlyToZero() throws {
        // 1) Pure helper aligns linear RMS floor with Silero pre-gate (0.004 ~= -48 dBFS)
        XCTAssertEqual(
            AudioCaptureEngine.visualLevelLinearRMSFloor,
            Float(ClientEnergyVAD.Configuration.defaultSileroRMSPreGateThreshold),
            accuracy: 1e-6
        )
        for roomNoiseRMS: Float in [0.0, 0.0005, 0.0020, 0.0039, -0.01, .nan] {
            XCTAssertEqual(
                AudioCaptureEngine.visualLevel(fromLinearRMS: roomNoiseRMS),
                0.0,
                accuracy: 1e-6,
                "Room noise RMS \(roomNoiseRMS) must map cleanly to 0.0"
            )
        }

        let lowSpeech = AudioCaptureEngine.visualLevel(fromLinearRMS: 0.01)
        let normalSpeech = AudioCaptureEngine.visualLevel(fromLinearRMS: 0.05)
        XCTAssertGreaterThan(lowSpeech, 0.10, "Speech RMS 0.01 must produce responsive visual level")
        XCTAssertGreaterThan(normalSpeech, lowSpeech)
        XCTAssertLessThanOrEqual(normalSpeech, 1.0)

        // 2) End-to-end processInputBuffer: speech rises cleanly, then realistic room noise (rms ~= 0.002)
        //    decays smoothedLevel all the way to exact 0.0 (snapping below silenceDeadbandThreshold)
        let engine = AudioCaptureEngine()
        var lastLevel: Float = -1
        engine.onAudioLevel = { rms, _ in
            lastLevel = rms
        }

        let monoFmt = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        let converter = try AudioCaptureEngine.makeCaptureConverter(from: monoFmt)
        let frames: AVAudioFrameCount = 960

        func makeSineBuffer(amplitude: Float) throws -> AVAudioPCMBuffer {
            let buf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: monoFmt, frameCapacity: frames))
            buf.frameLength = frames
            let ptr = try XCTUnwrap(buf.floatChannelData?[0])
            for i in 0..<Int(frames) {
                ptr[i] = amplitude * sinf(2.0 * Float.pi * 440.0 * Float(i) / 24_000.0)
            }
            return buf
        }

        let speechBuf = try makeSineBuffer(amplitude: 0.10) // linear rms ~= 0.0707
        let roomNoiseBuf = try makeSineBuffer(amplitude: 0.0028) // linear rms ~= 0.0020 (-54 dBFS)

        engine.processInputBuffer(speechBuf, captureConverter: converter)
        XCTAssertGreaterThan(lastLevel, 0.15)

        // Feed room noise frames with >16ms spacing until smoothed decay reaches 0.0
        for _ in 0..<30 {
            usleep(18_000)
            engine.processInputBuffer(roomNoiseBuf, captureConverter: converter)
            if lastLevel == 0.0 { break }
        }
        XCTAssertEqual(lastLevel, 0.0, accuracy: 1e-6, "Room noise (-54 dBFS) must decay smoothed visual level to exact 0.0")
    }
}
