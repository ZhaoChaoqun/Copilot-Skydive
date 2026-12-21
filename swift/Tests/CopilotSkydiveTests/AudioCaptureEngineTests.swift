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
    func testAgentSessionAlwaysSelectsResponsesVoiceDirectTransport() {
        let responsesCfg = EnvConfig(values: [
            "SKYDIVE_BACKEND": "responses-direct",
            "AZURE_OPENAI_ENDPOINT": "https://demo.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "test-key"
        ])
        let responsesTransport = AgentSession.makeDefaultTransport(
            config: responsesCfg,
            auth: AuthProvider(config: responsesCfg),
            telemetry: TelemetryLogger(config: responsesCfg, enabledOverride: false)
        )
        XCTAssertTrue(responsesTransport is ResponsesVoiceDirectTransport)

        let defaultCfg = EnvConfig(values: [:])
        let defaultTransport = AgentSession.makeDefaultTransport(
            config: defaultCfg,
            auth: AuthProvider(config: defaultCfg),
            telemetry: TelemetryLogger(config: defaultCfg, enabledOverride: false)
        )
        XCTAssertTrue(defaultTransport is ResponsesVoiceDirectTransport)
    }

    // MARK: - Fail-Open open_app & O(1) AXInspector.elementAtScreenPoint

    func testFailOpenNotInstalledPayloadIncludesRunningBrowsersAndWebAppHint() {
        let payload = DesktopActions.failOpenNotInstalledPayload(
            appName: "Microsoft Outlook",
            runningBrowsers: ["Google Chrome", "Safari"]
        )
        XCTAssertEqual(payload["ok"] as? Bool, false)
        XCTAssertEqual(payload["installed"] as? Bool, false)
        XCTAssertEqual(payload["requested_app"] as? String, "Microsoft Outlook")
        XCTAssertEqual(payload["running_browsers"] as? [String], ["Google Chrome", "Safari"])
        let hint = payload["hint"] as? String ?? ""
        XCTAssertTrue(hint.contains("Google Chrome"))
        XCTAssertTrue(hint.lowercased().contains("web"))
    }

    @MainActor
    func testAgentSessionOpenAppReturnsStructuredFailOpenWhenAppNotInstalled() async throws {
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

        let session = AgentSession(
            state: AppState(),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in frame },
            frontmostAppHook: { ("Google Chrome", "com.google.Chrome", 2001) },
            openAppHook: { _ in .failure(NSError(domain: "Test", code: 404, userInfo: [NSLocalizedDescriptionKey: "Application not found"])) },
            runningBrowsersHook: { ["Google Chrome", "Arc"] }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("open_app \"Microsoft Outlook\"\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !(await transport.userTexts).isEmpty && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.userTexts
        XCTAssertEqual(outputs.count, 1)
        let jsonStr = try XCTUnwrap(extractWireResultJSON(from: outputs[0].text))
        let dict = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any]
        )
        XCTAssertEqual(dict["ok"] as? Bool, false)
        XCTAssertEqual(dict["installed"] as? Bool, false)
        XCTAssertEqual(dict["running_browsers"] as? [String], ["Google Chrome", "Arc"])
        XCTAssertNotNil(dict["hint"] as? String)
    }

    func testAXInspectorPointElementInfoFormattingAndNonFiniteGuard() {
        let info = AXInspector.PointElementInfo(
            role: "AXButton",
            label: "Send",
            appName: "Microsoft Teams",
            pid: 4242
        )
        XCTAssertEqual(info.formatted, #"Button "Send" (Microsoft Teams)"#)

        let noLabel = AXInspector.PointElementInfo(
            role: "AXTextField",
            label: "",
            appName: "Safari",
            pid: 100
        )
        XCTAssertEqual(noLabel.formatted, "TextField (Safari)")

        // Non-finite coordinates safely return nil without hitting AX APIs
        XCTAssertNil(AXInspector.shared.elementAtScreenPoint(x: .nan, y: 100))
        XCTAssertNil(AXInspector.shared.elementAtScreenPoint(x: 100, y: .infinity))
    }

    @MainActor
    func testAgentSessionClickReportsLandedOnFromSinglePointAXHook() async throws {
        let transport = CaptureAudioMockTransport()
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let cg = try XCTUnwrap(ctx.makeImage())
        let frame = CapturedFrame(
            cgImage: cg,
            jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
            geometry: DisplayGeometry(displayID: 1, originX: 0, originY: 0, screenWidth: 1280, screenHeight: 720, imageWidth: 1280, imageHeight: 720),
            thumbnail: [UInt8](repeating: 100, count: 640),
            capturedAt: CFAbsoluteTimeGetCurrent()
        )

        let session = AgentSession(
            state: AppState(),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            captureFrameHook: { _ in frame },
            dockCheckHook: { _ in false },
            clickActionHook: { _, _, _, _ in },
            landedElementHook: { _ in #"Button "Send" (Microsoft Teams)"# },
            frontmostAppHook: { ("Microsoft Teams", "com.microsoft.teams2", 4242) },
            lumaChangedHook: { true }
        )

        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("click 640 360\n"))
        session.dispatchEventForTesting(.responseDone)

        let deadline = Date().addingTimeInterval(3.0)
        while Date() < deadline {
            if !(await transport.userTexts).isEmpty && !session.isToolRunnerActive { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }

        let outputs = await transport.userTexts
        XCTAssertEqual(outputs.count, 1)
        let jsonStr = try XCTUnwrap(extractWireResultJSON(from: outputs[0].text))
        let dict = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any]
        )
        XCTAssertEqual(dict["ok"] as? Bool, true)
        XCTAssertEqual(dict["landed_on"] as? String, #"Button "Send" (Microsoft Teams)"#)
        XCTAssertEqual(dict["screen_x"] as? Int, 640)
        XCTAssertEqual(dict["screen_y"] as? Int, 360)
    }
}
