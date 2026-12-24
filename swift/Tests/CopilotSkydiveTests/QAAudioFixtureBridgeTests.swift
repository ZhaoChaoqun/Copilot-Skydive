import AppKit
import Darwin
import Foundation
import XCTest
@testable import CopilotSkydive

final class QAAudioFixtureBridgeTests: XCTestCase {

    // MARK: - Helper: Unix Domain Socket JSON-Lines Client (runs off-main to avoid blocking @MainActor)

    private func sendSocketCommand(
        socketPath: String,
        payload: [String: Any]
    ) async throws -> [String: Any] {
        let reqData = try JSONSerialization.data(withJSONObject: payload, options: [])
        return try await Task.detached(priority: .userInitiated) {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else {
                throw NSError(domain: "QATestSocket", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "socket() failed"])
            }
            defer { Darwin.close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let utf8 = Array(socketPath.utf8)
            withUnsafeMutableBytes(of: &addr.sun_path) { raw in
                raw.initializeMemory(as: UInt8.self, repeating: 0)
                for i in 0..<min(utf8.count, 103) {
                    raw[i] = utf8[i]
                }
            }

            let connectRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard connectRes == 0 else {
                throw NSError(domain: "QATestSocket", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "connect() failed errno=\(errno)"])
            }

            var line = reqData
            line.append(0x0A)
            try line.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                var written = 0
                while written < line.count {
                    let n = Darwin.write(fd, base.advanced(by: written), line.count - written)
                    if n <= 0 {
                        throw NSError(domain: "QATestSocket", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "write() failed"])
                    }
                    written += n
                }
            }

            var response = Data()
            var buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &buf, buf.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw NSError(domain: "QATestSocket", code: Int(errno), userInfo: [NSLocalizedDescriptionKey: "read() failed"])
                }
                if n == 0 { break }
                response.append(contentsOf: buf[0..<n])
                if let nl = response.firstIndex(of: 0x0A) {
                    response = response.subdata(in: 0..<nl)
                    break
                }
            }

            guard let obj = try JSONSerialization.jsonObject(with: response) as? [String: Any] else {
                throw NSError(domain: "QATestSocket", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid JSON response"])
            }
            return obj
        }.value
    }

    private func makeTempSocketPath(_ suffix: String) -> String {
        let shortID = UUID().uuidString.prefix(8)
        return "/tmp/sdqa-\(suffix)-\(shortID).sock"
    }

    private func makeSineSamples(sampleRate: Int, durationMs: Int, frequency: Double = 440.0, amplitude: Double = 0.35) -> [Int16] {
        let count = (sampleRate * durationMs) / 1000
        return (0..<count).map { i in
            let v = amplitude * sin(2.0 * Double.pi * frequency * Double(i) / Double(sampleRate))
            return Int16(max(-32767.0, min(32767.0, (v * 32767.0).rounded())))
        }
    }

    // MARK: - 1. Strictly Opt-In Configuration

    func testConfigurationDisabledByDefaultWhenEnvOrFlagMissing() {
        let sockPath = makeTempSocketPath("disabled")

        // Normal launch: neither env nor flag
        XCTAssertNil(QAAudioFixtureConfiguration.resolve(arguments: ["CopilotSkydive"], environment: [:]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sockPath))

        // Flag only without SKYDIVE_QA_AUDIO_IPC=1
        XCTAssertNil(QAAudioFixtureConfiguration.resolve(
            arguments: ["CopilotSkydive", "--qa-control-socket", sockPath],
            environment: [:]
        ))

        // Wrong env value ("0" or "true")
        XCTAssertNil(QAAudioFixtureConfiguration.resolve(
            arguments: ["CopilotSkydive", "--qa-control-socket", sockPath],
            environment: ["SKYDIVE_QA_AUDIO_IPC": "0"]
        ))

        // Env=1 without --qa-control-socket
        XCTAssertNil(QAAudioFixtureConfiguration.resolve(
            arguments: ["CopilotSkydive"],
            environment: ["SKYDIVE_QA_AUDIO_IPC": "1"]
        ))

        // Missing socket value after flag
        XCTAssertNil(QAAudioFixtureConfiguration.resolve(
            arguments: ["CopilotSkydive", "--qa-control-socket"],
            environment: ["SKYDIVE_QA_AUDIO_IPC": "1"]
        ))

        // Both env=1 and flag present -> resolves cleanly
        let resolved = QAAudioFixtureConfiguration.resolve(
            arguments: ["CopilotSkydive", "--qa-control-socket", sockPath, "--qa-sandbox-mode"],
            environment: ["SKYDIVE_QA_AUDIO_IPC": "1"]
        )
        XCTAssertEqual(resolved, QAAudioFixtureConfiguration(socketPath: sockPath, sandboxMode: true))
    }

    // MARK: - 2. -55 dBFS Synthetic Room Noise Floor

    func testRoomNoiseFloorIsNonZeroAndBelowBlossomVisualFloor() {
        var gen = QARoomNoiseGenerator(seed: 42)
        let frame = gen.nextPCM16Frame(sampleCount: 960)
        XCTAssertEqual(frame.count, AudioCaptureEngine.chunkBytes, "Room noise frame must be exact 40ms (1920 bytes)")

        let peak = AudioCaptureEngine.maxAbsPCM16(frame)
        XCTAssertGreaterThan(peak, 20, "Room noise must NOT be digital zero")
        XCTAssertLessThan(peak, 400, "Room noise peak should stay near -55 dBFS")

        let rms = QARoomNoiseGenerator.linearRMS(of: frame)
        XCTAssertGreaterThan(rms, 0.0010, "Room noise linear RMS should be near -55 dBFS (~0.00178)")
        XCTAssertLessThan(
            rms,
            AudioCaptureEngine.visualLevelLinearRMSFloor,
            "Room noise RMS (\(rms)) must remain strictly below Blossom/Silero noise floor (0.004)"
        )
        XCTAssertEqual(
            AudioCaptureEngine.visualLevel(fromLinearRMS: rms),
            0.0,
            accuracy: 1e-6,
            "-55 dBFS room floor must gate Blossom visual level to exact 0.0 for 0-FPS dormancy"
        )
    }

    // MARK: - 3. WAV Loader (24 kHz & 48 kHz) & 40ms Chunk Framing

    func testWAVLoaderHandles24kHzAnd48kHzMonoPCM16IntoExact40msFrames() throws {
        // 24 kHz mono PCM16, 200ms = 4800 samples = 5 exact 40ms frames
        let samples24k = makeSineSamples(sampleRate: 24_000, durationMs: 200, amplitude: 0.4)
        let wav24k = QAWAVFixtureLoader.encodeMonoPCM16WAV(samples: samples24k, sampleRate: 24_000)
        let loaded24k = try QAWAVFixtureLoader.decodeWAVData(wav24k)
        XCTAssertEqual(loaded24k.sourceSampleRate, 24_000)
        XCTAssertEqual(loaded24k.sourceChannels, 1)
        XCTAssertEqual(loaded24k.pcm16Frames24kHz.count, 5)
        XCTAssertTrue(loaded24k.pcm16Frames24kHz.allSatisfy { $0.count == 1_920 })
        XCTAssertEqual(loaded24k.durationMs, 200.0, accuracy: 1.0)
        XCTAssertGreaterThan(AudioCaptureEngine.maxAbsPCM16(loaded24k.pcm16Frames24kHz[2]), 10_000)

        // 48 kHz mono PCM16, 200ms = 9600 samples -> cleanly resampled to ~4800 samples @ 24kHz (~5 frames)
        let samples48k = makeSineSamples(sampleRate: 48_000, durationMs: 200, amplitude: 0.4)
        let wav48k = QAWAVFixtureLoader.encodeMonoPCM16WAV(samples: samples48k, sampleRate: 48_000)
        let loaded48k = try QAWAVFixtureLoader.decodeWAVData(wav48k)
        XCTAssertEqual(loaded48k.sourceSampleRate, 48_000)
        XCTAssertEqual(loaded48k.sourceChannels, 1)
        XCTAssertEqual(loaded48k.pcm16Frames24kHz.count, 5, accuracy: 1)
        XCTAssertTrue(loaded48k.pcm16Frames24kHz.allSatisfy { $0.count == 1_920 })
        XCTAssertEqual(loaded48k.durationMs, 200.0, accuracy: 10.0)
        XCTAssertGreaterThan(AudioCaptureEngine.maxAbsPCM16(loaded48k.pcm16Frames24kHz[2]), 8_000)

        // Partial tail frame (100ms = 2.5 frames -> 3 exact 1920-byte frames with non-zero room noise tail)
        let samples100ms = makeSineSamples(sampleRate: 24_000, durationMs: 100, amplitude: 0.3)
        let wav100ms = QAWAVFixtureLoader.encodeMonoPCM16WAV(samples: samples100ms, sampleRate: 24_000)
        let loaded100ms = try QAWAVFixtureLoader.decodeWAVData(wav100ms)
        XCTAssertEqual(loaded100ms.pcm16Frames24kHz.count, 3)
        XCTAssertTrue(loaded100ms.pcm16Frames24kHz.allSatisfy { $0.count == 1_920 })

        // Reject invalid header
        XCTAssertThrowsError(try QAWAVFixtureLoader.decodeWAVData(Data("NOT_A_WAV".utf8)))
    }

    // MARK: - 4. Unix Domain Socket RPC Round-Trip (`ping`, `ui_snapshot`, `play_wav`) & Cleanup

    @MainActor
    func testUnixSocketRPCRoundTripAndCleanup() async throws {
        let socketPath = makeTempSocketPath("rpc")
        let wavURL = URL(fileURLWithPath: "/tmp/sdqa-test-\(UUID().uuidString.prefix(8)).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        // Write a 48kHz mono PCM16 test utterance (160ms = 4 frames @ 24kHz)
        let wavBytes = QAWAVFixtureLoader.encodeMonoPCM16WAV(
            samples: makeSineSamples(sampleRate: 48_000, durationMs: 160, frequency: 660.0, amplitude: 0.45),
            sampleRate: 48_000
        )
        try wavBytes.write(to: wavURL)

        let audio = AudioCaptureEngine()
        let pcmLock = NSLock()
        var receivedChunks: [Data] = []
        var maxSpeechPeak = 0
        audio.onPCMChunk = { chunk in
            let peak = AudioCaptureEngine.maxAbsPCM16(chunk)
            pcmLock.lock()
            receivedChunks.append(chunk)
            if peak > maxSpeechPeak { maxSpeechPeak = peak }
            pcmLock.unlock()
        }

        let state = AppState()
        state.phase = .listening
        state.isVoiceActive = true
        state.isMuted = false
        state.streamingAnswer = "正在处理"
        state.streamingAnswerIsProse = true
        let composer = ComposerPanelController(state: state)

        var startCount = 0
        var stopCount = 0
        var interruptCount = 0
        var stopAllCount = 0
        var resetCount = 0

        let sandbox = QASandboxPolicy(enabled: false)
        let config = QAAudioFixtureConfiguration(socketPath: socketPath, sandboxMode: true)
        let hooks = QAAudioFixtureHooks(
            onStartVoice: {
                startCount += 1
                try? audio.start()
            },
            onStopVoice: {
                stopCount += 1
                audio.stop()
            },
            onToggleMute: { explicit in
                let target = explicit ?? !state.isMuted
                state.isMuted = target
                audio.setMuted(target)
                return state.isMuted
            },
            onInterrupt: { interruptCount += 1 },
            onStopAll: {
                stopAllCount += 1
                audio.stop()
            },
            onResetSession: { resetCount += 1 },
            onUISnapshot: { composer.qaUISnapshot() },
            sessionIDProvider: { "test1234" }
        )

        // Use fast 5ms interval in unit tests so playback completes rapidly while exercising real monotonic loop.
        let bridge = QAAudioFixtureBridge(
            configuration: config,
            audioEngine: audio,
            hooks: hooks,
            sandboxPolicy: sandbox,
            frameIntervalNs: 5_000_000
        )
        try bridge.start()
        defer { bridge.stop() }

        XCTAssertTrue(bridge.isRunning)
        XCTAssertTrue(FileManager.default.fileExists(atPath: socketPath))
        XCTAssertTrue(sandbox.isEnabled, "sandboxMode=true in config must enable sandbox policy")

        // Verify strict 0600 permissions on Unix Domain Socket
        let attrs = try FileManager.default.attributesOfItem(atPath: socketPath)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? -1
        XCTAssertEqual(perms & 0o777, 0o600, "QA control socket must enforce 0600 permissions")

        // 1) ping
        let pingResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "ping"])
        XCTAssertEqual(pingResp["ok"] as? Bool, true)
        XCTAssertEqual(pingResp["pid"] as? Int, Int(getpid()))
        XCTAssertEqual(pingResp["sandbox_mode"] as? Bool, true)
        XCTAssertEqual(pingResp["sid"] as? String, "test1234")

        // 2) ui_snapshot
        let snapResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "ui_snapshot"])
        XCTAssertEqual(snapResp["ok"] as? Bool, true)
        XCTAssertEqual(snapResp["phase"] as? String, "listening")
        XCTAssertEqual(snapResp["isVoiceActive"] as? Bool, true)
        XCTAssertEqual(snapResp["isMuted"] as? Bool, false)
        XCTAssertEqual(snapResp["isTextComposing"] as? Bool, false)
        XCTAssertTrue(snapResp.keys.contains("lastError"))
        XCTAssertTrue(snapResp.keys.contains("blossomStatusMode"))
        XCTAssertTrue(snapResp.keys.contains("blossomStatusLabel"))
        XCTAssertEqual(snapResp["streamingAnswer"] as? String, "正在处理")
        XCTAssertEqual(snapResp["streamingAnswerIsProse"] as? Bool, true)
        XCTAssertTrue(snapResp.keys.contains("composerRect"))
        XCTAssertTrue(snapResp.keys.contains("statusPillRect"))
        XCTAssertEqual(snapResp["errorPillVisible"] as? Bool, false)
        XCTAssertEqual(snapResp["desktopDrawingsCount"] as? Int, 0)
        XCTAssertEqual(snapResp["floatingLabelsCount"] as? Int, 0)
        XCTAssertEqual(snapResp["activeCanvasesCount"] as? Int, 0)
        XCTAssertTrue(snapResp.keys.contains("isDisplayLinkPaused"))

        // 3) play_wav before start_voice must fail cleanly with voice_not_active
        let notActiveResp = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path
        ])
        XCTAssertEqual(notActiveResp["ok"] as? Bool, false)
        XCTAssertEqual(notActiveResp["error"] as? String, "voice_not_active")

        // 4) start_voice -> continuous room noise begins streaming automatically
        let startResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "start_voice"])
        XCTAssertEqual(startResp["ok"] as? Bool, true)
        XCTAssertEqual(startCount, 1)
        XCTAssertTrue(audio.running)

        // Allow a few room-noise frames to stream before utterance
        try await Task.sleep(nanoseconds: 30_000_000)
        let preSpeechChunks = pcmLock.withLock { receivedChunks.count }
        XCTAssertGreaterThanOrEqual(preSpeechChunks, 1, "Continuous -55 dBFS room noise must stream between utterances")

        // 5) play_wav -> feeds resampled 48kHz->24kHz frames through AudioCaptureEngine.onPCMChunk
        let playResp = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path,
            "gain": 1.0,
            "mirror_audio": false
        ])
        XCTAssertEqual(playResp["ok"] as? Bool, true)
        let startMono = try XCTUnwrap(playResp["start_mono_ns"] as? NSNumber).uint64Value
        let endMono = try XCTUnwrap(playResp["end_mono_ns"] as? NSNumber).uint64Value
        let durationMs = try XCTUnwrap(playResp["duration_ms"] as? NSNumber).doubleValue
        let framesSent = try XCTUnwrap(playResp["frames_sent"] as? NSNumber).intValue
        XCTAssertGreaterThan(startMono, 0)
        XCTAssertGreaterThan(endMono, startMono)
        XCTAssertGreaterThan(durationMs, 0)
        XCTAssertGreaterThanOrEqual(framesSent, 4)
        XCTAssertEqual((playResp["dropped_frames"] as? NSNumber)?.intValue, 0)

        let postSpeechPeak = pcmLock.withLock { maxSpeechPeak }
        XCTAssertGreaterThan(postSpeechPeak, 8_000, "Utterance PCM energy must flow through AudioCaptureEngine.onPCMChunk")

        // 6) toggle_mute / interrupt / reset_session / stop_all / stop_voice
        let muteResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "toggle_mute", "muted": true])
        XCTAssertEqual(muteResp["ok"] as? Bool, true)
        XCTAssertEqual(muteResp["isMuted"] as? Bool, true)
        XCTAssertTrue(audio.muted)

        let intResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "interrupt"])
        XCTAssertEqual(intResp["ok"] as? Bool, true)
        XCTAssertEqual(interruptCount, 1)

        let resetResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "reset_session"])
        XCTAssertEqual(resetResp["ok"] as? Bool, true)
        XCTAssertEqual(resetCount, 1)

        let stopAllResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "stop_all"])
        XCTAssertEqual(stopAllResp["ok"] as? Bool, true)
        XCTAssertEqual(stopAllCount, 1)

        let stopVoiceResp = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "stop_voice"])
        XCTAssertEqual(stopVoiceResp["ok"] as? Bool, true)
        XCTAssertEqual(stopCount, 1)

        // 7) Socket cleanup on stop()
        bridge.stop()
        XCTAssertFalse(bridge.isRunning)
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketPath), "Unix socket must be unlinked on shutdown")
    }

    // MARK: - 5. QA Safety Sandbox Policy (`--qa-sandbox-mode`)

    func testQASandboxPolicyBlocksForbiddenAppsAndOutsideDestructiveCommandsOnlyWhenEnabled() {
        let disabledPolicy = QASandboxPolicy(enabled: false)
        let enabledPolicy = QASandboxPolicy(enabled: true)

        let mailApp = AppIdentity(name: "Mail", bundleID: "com.apple.mail", pid: 101)
        let messagesApp = AppIdentity(name: "Messages", bundleID: "com.apple.MobileSMS", pid: 102)
        let teamsApp = AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 103)
        let slackApp = AppIdentity(name: "Slack", bundleID: "com.tinyspeck.slackmacgap", pid: 104)
        let settingsApp = AppIdentity(name: "System Settings", bundleID: "com.apple.systempreferences", pid: 105)
        let chromeApp = AppIdentity(name: "Google Chrome", bundleID: "com.google.Chrome", pid: 106)

        let clickCmd = SkydiveAppEvent.Command(kind: .click, button: .left)
        let inkCmd = SkydiveAppEvent.Command(kind: .ink)

        // Disabled policy never blocks
        XCTAssertNil(disabledPolicy.evaluate(command: clickCmd, frontmostApp: mailApp))

        // Enabled policy blocks Mail, Messages, Teams, Slack, System Settings
        for blockedApp in [mailApp, messagesApp, teamsApp, slackApp, settingsApp] {
            let reason = enabledPolicy.evaluate(command: clickCmd, frontmostApp: blockedApp)
            XCTAssertNotNil(reason, "Expected QA_SANDBOX_POLICY to block \(blockedApp.name)")
            XCTAssertTrue(reason?.contains("QA_SANDBOX_POLICY") == true)
        }

        // Enabled policy allows browser sandbox & local overlays
        XCTAssertNil(enabledPolicy.evaluate(command: clickCmd, frontmostApp: chromeApp))
        XCTAssertNil(enabledPolicy.evaluate(command: inkCmd, frontmostApp: mailApp))

        // Destructive text commands outside /tmp/skydive-qa-sandbox/ are blocked
        let badRm = SkydiveAppEvent.Command(kind: .text, text: "rm -rf ~/Documents/important")
        XCTAssertNotNil(enabledPolicy.evaluate(command: badRm, frontmostApp: chromeApp))

        let badSudo = SkydiveAppEvent.Command(kind: .text, text: "sudo launchctl unload /Library/foo")
        XCTAssertNotNil(enabledPolicy.evaluate(command: badSudo, frontmostApp: chromeApp))

        // Cleanup strictly inside /tmp/skydive-qa-sandbox/ is permitted
        let safeRm = SkydiveAppEvent.Command(kind: .text, text: "rm -rf /tmp/skydive-qa-sandbox/run1")
        XCTAssertNil(enabledPolicy.evaluate(command: safeRm, frontmostApp: chromeApp))

        // Normal prose (e.g. S03 mock mail haiku) is permitted
        let haikuText = SkydiveAppEvent.Command(kind: .text, text: "Skydive glides swiftly across the desktop.")
        XCTAssertNil(enabledPolicy.evaluate(command: haikuText, frontmostApp: chromeApp))

        // Grok-1: Background visible banned window at click `screenPoint` is blocked even when Chrome is frontmost
        let pointAwarePolicy = QASandboxPolicy(
            enabled: true,
            windowOwnerAtPointProvider: { pt in
                pt.x > 500 ? mailApp : chromeApp
            },
            spotlightVisibleProvider: { false }
        )
        XCTAssertNil(pointAwarePolicy.evaluate(command: clickCmd, frontmostApp: chromeApp, screenPoint: CGPoint(x: 200, y: 200)))
        let bgBlock = pointAwarePolicy.evaluate(command: clickCmd, frontmostApp: chromeApp, screenPoint: CGPoint(x: 800, y: 200))
        XCTAssertNotNil(bgBlock, "Clicking visible Mail window under cursor must be blocked even if Chrome is frontmost")
        XCTAssertTrue(bgBlock?.contains("QA_SANDBOX_POLICY") == true)

        // Grok-1: Typing banned app names into Spotlight (com.apple.campo / Spotlight) is blocked
        let spotlightPolicy = QASandboxPolicy(
            enabled: true,
            windowOwnerAtPointProvider: { _ in nil },
            spotlightVisibleProvider: { true }
        )
        let spotlightApp = AppIdentity(name: "Siri", bundleID: "com.apple.campo", pid: 201)
        let mailQuery = SkydiveAppEvent.Command(kind: .text, text: "Mail")
        let slackQuery = SkydiveAppEvent.Command(kind: .text, text: "Slack")
        let textEditQuery = SkydiveAppEvent.Command(kind: .text, text: "TextEdit")
        XCTAssertNotNil(spotlightPolicy.evaluate(command: mailQuery, frontmostApp: spotlightApp))
        XCTAssertNotNil(spotlightPolicy.evaluate(command: slackQuery, frontmostApp: chromeApp))
        XCTAssertNil(spotlightPolicy.evaluate(command: textEditQuery, frontmostApp: spotlightApp))
        // Typing "Mail" in Chrome when Spotlight is NOT visible stays allowed (no false positive on S03 compose)
        XCTAssertNil(pointAwarePolicy.evaluate(command: mailQuery, frontmostApp: chromeApp))
    }

    func testQAVFSIsolationAndTelemetryLoggerSchemaFields() throws {
        // P0-1: QA isolated VFS lives strictly inside /tmp/skydive-qa-sandbox/ and never touches production default root
        let isolated = QAAudioFixtureConfiguration.makeIsolatedVFSDirectory(pid: 99999, runNonce: "abcd1234")
        XCTAssertTrue(QASandboxPolicy.isPathInsideSandbox(isolated.path))
        XCTAssertNotEqual(isolated, VFSMemoryStore.defaultRootDirectory)

        // P0-2: TelemetryLogger stamps `mono_ns` on every event and `generation`/`composer_holds_key_focus`/`bundle_id` on `tool.call`
        let logURL = URL(fileURLWithPath: "/tmp/sdqa-telemetry-\(UUID().uuidString.prefix(8)).jsonl")
        defer { try? FileManager.default.removeItem(at: logURL) }
        let logger = TelemetryLogger(enabledOverride: true, keepTextOverride: true, saveScreenshotsOverride: false, eventsFileURL: logURL)
        logger.newTurn(source: "voice", prompt: "hello", frontmostApp: "Finder", generation: 7)
        logger.logToolCall(
            step: 1,
            tool: "click",
            ok: true,
            durationMs: 12.5,
            frontmostApp: "Finder",
            generation: 7,
            composerHoldsKeyFocus: false,
            bundleID: "com.apple.finder"
        )
        logger.finishTurn(status: "completed", interrupted: false, generation: 7)
        logger.flush()

        let lines = try String(contentsOf: logURL, encoding: .utf8)
            .split(separator: "\n")
            .map { try XCTUnwrap(JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any]) }
        XCTAssertEqual(lines.count, 3)
        for record in lines {
            let mono = (record["mono_ns"] as? NSNumber)?.uint64Value ?? 0
            XCTAssertGreaterThan(mono, 0, "Every telemetry event must include monotonic uptime mono_ns")
        }
        let toolEvent = lines[1]
        XCTAssertEqual(toolEvent["name"] as? String, "tool.call")
        XCTAssertEqual((toolEvent["generation"] as? NSNumber)?.uint64Value, 7)
        XCTAssertEqual(toolEvent["composer_holds_key_focus"] as? Bool, false)
        XCTAssertEqual(toolEvent["bundle_id"] as? String, "com.apple.finder")
    }

    @MainActor
    func testPlaybackDeliveryAccountingCancellationAndShapeBreakdownInUISnapshot() async throws {
        let socketPath = makeTempSocketPath("acct")
        let wavURL = URL(fileURLWithPath: "/tmp/sdqa-acct-\(UUID().uuidString.prefix(8)).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let wavBytes = QAWAVFixtureLoader.encodeMonoPCM16WAV(
            samples: makeSineSamples(sampleRate: 24_000, durationMs: 240, frequency: 440.0, amplitude: 0.4),
            sampleRate: 24_000
        )
        try wavBytes.write(to: wavURL)

        let audio = AudioCaptureEngine()
        let state = AppState()
        state.phase = .listening
        state.isVoiceActive = true
        // Populate desktop flower pen + enclosing circle + canvas "a" rect for P1-6 S06 verification
        state.drawnShapes = [
            DrawnShape(kind: .pen, color: .defaultCyan, points: [CGPoint(x: 100, y: 100), CGPoint(x: 120, y: 120)]),
            DrawnShape(kind: .circle, color: .parse("blue"), center: CGPoint(x: 110, y: 110), radius: 50),
            DrawnShape(kind: .rect, color: .defaultCyan, rect: CGRect(x: 10, y: 10, width: 40, height: 30), canvasID: "a")
        ]
        let composer = ComposerPanelController(state: state)

        let bridge = QAAudioFixtureBridge(
            configuration: QAAudioFixtureConfiguration(socketPath: socketPath, sandboxMode: true),
            audioEngine: audio,
            hooks: QAAudioFixtureHooks(
                onStartVoice: { try? audio.start() },
                onStopVoice: { audio.stop() },
                onUISnapshot: { composer.qaUISnapshot() },
                vfsIsolated: true
            ),
            sandboxPolicy: QASandboxPolicy(enabled: true),
            frameIntervalNs: 10_000_000
        )
        try bridge.start()
        defer { bridge.stop() }

        // ping reports vfs_isolated == true
        let ping = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "ping"])
        XCTAssertEqual(ping["vfs_isolated"] as? Bool, true)

        // ui_snapshot reports shapeCountsByKind and shapeCountsByCanvas
        let snap = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "ui_snapshot"])
        let byKind = try XCTUnwrap(snap["shapeCountsByKind"] as? [String: Int])
        let byCanvas = try XCTUnwrap(snap["shapeCountsByCanvas"] as? [String: Int])
        XCTAssertEqual(byKind["pen"], 1)
        XCTAssertEqual(byKind["circle"], 1)
        XCTAssertEqual(byKind["rect"], 1)
        XCTAssertEqual(byCanvas["desktop"], 2)
        XCTAssertEqual(byCanvas["a"], 1)

        // Honest delivery accounting on normal play_wav
        _ = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "start_voice"])
        let play = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path,
            "playback_id": "pb-ok-1"
        ])
        XCTAssertEqual(play["ok"] as? Bool, true)
        XCTAssertEqual(play["playback_id"] as? String, "pb-ok-1")
        let framesSent = try XCTUnwrap(play["frames_sent"] as? NSNumber).intValue
        let deliveredFrames = try XCTUnwrap(play["delivered_frames"] as? NSNumber).intValue
        let mediaDurationMs = try XCTUnwrap(play["media_duration_ms"] as? NSNumber).doubleValue
        let deliveryDurationMs = try XCTUnwrap(play["delivery_duration_ms"] as? NSNumber).doubleValue
        XCTAssertEqual(deliveredFrames, framesSent)
        XCTAssertEqual(mediaDurationMs, Double(framesSent) * 40.0, accuracy: 0.01)
        XCTAssertEqual((play["duration_ms"] as? NSNumber)?.doubleValue ?? 0, mediaDurationMs, accuracy: 0.01)
        XCTAssertGreaterThan(deliveryDurationMs, 0.0)
        XCTAssertEqual((play["dropped_frames"] as? NSNumber)?.intValue, 0)
        XCTAssertNotNil(play["late_frames"])

        // P1-3: Very short timeout_sec cancels playback cleanly by ID without hanging or bleeding into next playback
        let timedOut = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path,
            "playback_id": "pb-timeout-1",
            "timeout_sec": 0.015
        ])
        XCTAssertEqual(timedOut["ok"] as? Bool, false)
        XCTAssertEqual(timedOut["error"] as? String, "play_wav_timeout")
        XCTAssertEqual(timedOut["playback_id"] as? String, "pb-timeout-1")

        // Next playback succeeds cleanly after cancelled timed-out playback
        let nextPlay = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path,
            "playback_id": "pb-ok-2"
        ])
        XCTAssertEqual(nextPlay["ok"] as? Bool, true)
        XCTAssertEqual(nextPlay["playback_id"] as? String, "pb-ok-2")
    }

    @MainActor
    func testMutedFixtureDropsPCMChunksAndErrorSnapshotKeepsStatusPillNonOverlapping() async throws {
        let socketPath = makeTempSocketPath("muteerr")
        let wavURL = URL(fileURLWithPath: "/tmp/sdqa-mute-\(UUID().uuidString.prefix(8)).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        let wavBytes = QAWAVFixtureLoader.encodeMonoPCM16WAV(
            samples: makeSineSamples(sampleRate: 24_000, durationMs: 120, frequency: 520.0, amplitude: 0.5),
            sampleRate: 24_000
        )
        try wavBytes.write(to: wavURL)

        let audio = AudioCaptureEngine()
        let chunkCountLock = NSLock()
        var chunkCountWhileMuted = 0
        audio.onPCMChunk = { _ in
            chunkCountLock.withLock { chunkCountWhileMuted += 1 }
        }

        let state = AppState()
        state.phase = .listening
        state.isVoiceActive = true
        state.lastError = "Transient network hiccup"
        let composer = ComposerPanelController(state: state)
        composer.show()
        defer { composer.hide() }

        let bridge = QAAudioFixtureBridge(
            configuration: QAAudioFixtureConfiguration(socketPath: socketPath, sandboxMode: false),
            audioEngine: audio,
            hooks: QAAudioFixtureHooks(
                onStartVoice: { try? audio.start() },
                onStopVoice: { audio.stop() },
                onToggleMute: { explicit in
                    let target = explicit ?? !state.isMuted
                    state.isMuted = target
                    audio.setMuted(target)
                    return state.isMuted
                },
                onUISnapshot: { composer.qaUISnapshot() }
            ),
            sandboxPolicy: QASandboxPolicy(enabled: false),
            frameIntervalNs: 5_000_000
        )
        try bridge.start()
        defer { bridge.stop() }

        // Verify errorPillVisible + non-overlapping statusPillRect in live ui_snapshot
        let snap = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "ui_snapshot"])
        XCTAssertEqual(snap["errorPillVisible"] as? Bool, true)
        XCTAssertEqual(snap["lastError"] as? String, "Transient network hiccup")
        if let errDict = snap["errorPillRect"] as? [String: Any],
           let statusDict = snap["statusPillRect"] as? [String: Any],
           let ex = errDict["x"] as? Double, let ey = errDict["y"] as? Double,
           let ew = errDict["width"] as? Double, let eh = errDict["height"] as? Double,
           let sx = statusDict["x"] as? Double, let sy = statusDict["y"] as? Double,
           let sw = statusDict["width"] as? Double, let sh = statusDict["height"] as? Double {
            let errRect = CGRect(x: ex, y: ey, width: ew, height: eh)
            let statusRect = CGRect(x: sx, y: sy, width: sw, height: sh)
            XCTAssertFalse(errRect.intersects(statusRect), "Error micro-pill must never overlap Status pill")
        }

        // Start voice, mute immediately, then play WAV -> zero PCM chunks emitted to downstream VAD/ASR
        _ = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "start_voice"])
        _ = try await sendSocketCommand(socketPath: socketPath, payload: ["cmd": "toggle_mute", "muted": true])
        chunkCountLock.withLock { chunkCountWhileMuted = 0 }

        let playResp = try await sendSocketCommand(socketPath: socketPath, payload: [
            "cmd": "play_wav",
            "path": wavURL.path
        ])
        XCTAssertEqual(playResp["ok"] as? Bool, true)
        XCTAssertEqual(chunkCountLock.withLock { chunkCountWhileMuted }, 0, "Muted fixture audio must emit 0 PCM chunks")
    }
}
