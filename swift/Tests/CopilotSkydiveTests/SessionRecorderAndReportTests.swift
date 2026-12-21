import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Test Doubles

private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        self.storage = value
    }

    var value: Value {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}

private final class MockRecordingProcessHandle: RecordingProcessHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var exitStatusValue: Int32 = 0
    private var unexpectedExitHandler: (@Sendable (Int32) -> Void)?

    public let processIdentifier: Int32
    public private(set) var receivedSignals: [String] = []

    var exitOnInterrupt = true
    var exitOnTerminate = true
    var exitOnKill = true
    var onInterruptHook: (@Sendable () -> Void)?
    var onTerminateHook: (@Sendable () -> Void)?
    var onKillHook: (@Sendable () -> Void)?

    init(pid: Int32 = 42424) {
        self.processIdentifier = pid
    }

    var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    var terminationStatus: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return exitStatusValue
    }

    var onUnexpectedExit: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unexpectedExitHandler
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            unexpectedExitHandler = newValue
        }
    }

    func sendInterrupt() {
        lock.lock()
        receivedSignals.append("SIGINT")
        let shouldExit = exitOnInterrupt
        let hook = onInterruptHook
        lock.unlock()

        hook?()
        if shouldExit {
            lock.lock()
            running = false
            exitStatusValue = 0
            lock.unlock()
        }
    }

    func sendTerminate() {
        lock.lock()
        receivedSignals.append("SIGTERM")
        let shouldExit = exitOnTerminate
        let hook = onTerminateHook
        lock.unlock()

        hook?()
        if shouldExit {
            lock.lock()
            running = false
            exitStatusValue = 15
            lock.unlock()
        }
    }

    func sendKill() {
        lock.lock()
        receivedSignals.append("SIGKILL")
        let shouldExit = exitOnKill
        let hook = onKillHook
        lock.unlock()

        hook?()
        if shouldExit {
            lock.lock()
            running = false
            exitStatusValue = 9
            lock.unlock()
        }
    }

    func waitUntilExit(timeout: TimeInterval) -> Bool {
        lock.lock()
        let exited = !running
        lock.unlock()
        return exited
    }

    func simulateUnexpectedExit(status: Int32) {
        lock.lock()
        running = false
        exitStatusValue = status
        let cb = unexpectedExitHandler
        lock.unlock()
        cb?(status)
    }
}

private actor RecorderTestMockTransport: RealtimeTransport {
    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var toolOutputsCount = 0
    var userTextsCount = 0
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func connect() async throws {
        isConnected = true
        eventHandler?(.connected(backend: "MockRealtime"))
    }

    func disconnect() async {
        isConnected = false
    }

    func connected() async -> Bool { isConnected }

    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTextsCount += 1
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputsCount += 1
        if triggerResponse { createResponseCount += 1 }
    }

    func createResponse() async throws {
        createResponseCount += 1
    }

    func cancelResponse() async {}

    func emit(_ event: RealtimeEvent) {
        eventHandler?(event)
    }
}

// MARK: - QuickTime / Image Helpers

private func makeQuickTimeBox(type: String, payload: Data) -> Data {
    let size = UInt32(8 + payload.count)
    var out = Data()
    var be = size.bigEndian
    out.append(Data(bytes: &be, count: 4))
    out.append(Data(type.utf8.prefix(4)))
    out.append(payload)
    return out
}

private func makeExtended64QuickTimeBox(type: String, payload: Data) -> Data {
    var out = Data()
    var marker = UInt32(1).bigEndian
    out.append(Data(bytes: &marker, count: 4))
    out.append(Data(type.utf8.prefix(4)))
    var size64 = UInt64(16 + payload.count).bigEndian
    out.append(Data(bytes: &size64, count: 8))
    out.append(payload)
    return out
}

private func makeValidQuickTimeMovData() -> Data {
    var data = Data()
    data.append(makeQuickTimeBox(type: "ftyp", payload: Data("qt  \0\0\0\0qt  ".utf8)))
    data.append(makeQuickTimeBox(type: "mdat", payload: Data(repeating: 0xAB, count: 64)))
    data.append(makeQuickTimeBox(type: "moov", payload: Data(repeating: 0xCD, count: 32)))
    return data
}

private func makeCorruptQuickTimeMovData() -> Data {
    var data = Data()
    data.append(makeQuickTimeBox(type: "ftyp", payload: Data("qt  \0\0\0\0qt  ".utf8)))
    data.append(makeQuickTimeBox(type: "mdat", payload: Data(repeating: 0xEF, count: 64)))
    return data
}

private func makeTinyJPEG() -> Data {
    // Minimal synthetic 4x4 JPEG via CGImage + NSBitmapImageRep
    let width = 4
    let height = 4
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: 0.1, green: 0.5, blue: 0.9, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cgImage)
    return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) ?? Data([0xFF, 0xD8, 0xFF, 0xD9])
}

private func makeMockCapturedFrame(fillRed: CGFloat = 0.2) -> CapturedFrame {
    let width = 100
    let height = 80
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(red: fillRed, green: 0.3, blue: 0.6, alpha: 1.0)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let cgImage = ctx.makeImage()!
    let rep = NSBitmapImageRep(cgImage: cgImage)
    let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.7]) ?? Data([0xFF, 0xD8, 0xFF, 0xD9])
    let geo = DisplayGeometry(
        displayID: 1,
        originX: 0,
        originY: 0,
        screenWidth: 1440,
        screenHeight: 900,
        imageWidth: width,
        imageHeight: height
    )
    let thumb = [UInt8](repeating: UInt8(min(255, max(0, Int(fillRed * 255)))), count: 32 * 18)
    return CapturedFrame(
        cgImage: cgImage,
        jpegData: jpeg,
        geometry: geo,
        thumbnail: thumb,
        capturedAt: CFAbsoluteTimeGetCurrent()
    )
}

// MARK: - Tests

final class SessionRecorderAndReportTests: XCTestCase {

    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-recorder-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempDir {
            try? FileManager.default.removeItem(at: tempDir)
        }
    }

    // MARK: 1. EnvConfig recording flags

    func testEnvConfigRecordingDefaultsAndOverrides() {
        let defaults = EnvConfig(values: [:])
        XCTAssertTrue(defaults.autoRecord)
        XCTAssertTrue(defaults.recordAudio)
        XCTAssertNil(defaults.recordDir)

        let custom = EnvConfig(values: [
            "SKYDIVE_AUTO_RECORD": "0",
            "SKYDIVE_RECORD_AUDIO": "false",
            "SKYDIVE_RECORD_DIR": "/tmp/custom-skydive-logs"
        ])
        XCTAssertFalse(custom.autoRecord)
        XCTAssertFalse(custom.recordAudio)
        XCTAssertEqual(custom.recordDir, "/tmp/custom-skydive-logs")
        XCTAssertEqual(
            SessionRecorder.defaultLogsBaseDirectory(config: custom).path,
            "/tmp/custom-skydive-logs"
        )
    }

    // MARK: 2. StarDive 6-clock latency calculation & invariants

    func testSixClockLatencyCalculationFirstWriteWinsAndMultiTurnSummary() throws {
        let legacyURL = tempDir.appendingPathComponent("legacy.jsonl")
        let sessionEventsURL = tempDir.appendingPathComponent("events.jsonl")
        let logger = TelemetryLogger(keepTextOverride: true, eventsFileURL: legacyURL)

        let anchor: CFAbsoluteTime = 10_000.0
        logger.bindSessionOutput(eventsURL: sessionEventsURL, anchorTime: anchor, resetSessionMetrics: true)

        // Turn 1: voice turn with speech start -> endpoint -> feedback -> pointer -> action -> answer -> done
        logger.markSpeechStarted(at: anchor + 1.0)
        let speechDur = logger.consumeSpeechDurationMs(at: anchor + 2.2)
        XCTAssertEqual(speechDur ?? -1, 1200.0, accuracy: 0.2)

        let t1 = logger.newTurn(source: "voice", prompt: "点击打开设置", frontmostApp: "Finder", at: anchor + 2.2)
        XCTAssertEqual(t1, 1)

        // Endpoint sets clock origin to anchor + 2.2 (explicitMs captures speech/endpoint latency)
        let ep1 = logger.markClock(.endpoint, at: anchor + 2.2, explicitMs: 180.0)
        XCTAssertEqual(ep1 ?? -1, 180.0, accuracy: 0.2)
        // First-write-wins: second endpoint mark must be ignored
        XCTAssertNil(logger.markClock(.endpoint, at: anchor + 2.5, explicitMs: 999.0))

        // Feedback at +0.15s after endpoint => 150ms
        XCTAssertEqual(logger.markClock(.feedback, at: anchor + 2.35) ?? -1, 150.0, accuracy: 0.2)
        XCTAssertNil(logger.markClock(.feedback, at: anchor + 2.9)) // first-write-wins

        // Pointer via logPointer at +0.32s => 320ms
        logger.logPointer(kind: "cursor", x: 640, y: 360, label: "Settings", at: anchor + 2.52)

        // Action at +0.55s => 550ms
        XCTAssertEqual(logger.markClock(.action, at: anchor + 2.75) ?? -1, 550.0, accuracy: 0.2)
        XCTAssertNil(logger.markClock(.action, at: anchor + 3.0))

        // Answer at +0.85s => 850ms
        logger.logAssistantFirstToken("好的", at: anchor + 3.05)
        XCTAssertNil(logger.markClock(.answer, at: anchor + 3.5))

        // Multimodal resource counters
        logger.recordFrameToModel(count: 2)
        logger.recordToolCallCount(count: 3)

        // Finish turn at +1.40s => done = 1400ms
        let turn1Metrics = logger.finishTurn(status: "completed", at: anchor + 3.60)
        XCTAssertNotNil(turn1Metrics)
        XCTAssertEqual(turn1Metrics?.endpointMs ?? -1, 180.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.feedbackMs ?? -1, 150.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.pointerMs ?? -1, 320.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.actionMs ?? -1, 550.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.answerMs ?? -1, 850.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.doneMs ?? -1, 1400.0, accuracy: 0.2)
        XCTAssertEqual(turn1Metrics?.framesToModel, 2)
        XCTAssertEqual(turn1Metrics?.toolCallsCount, 3)
        XCTAssertEqual(turn1Metrics?.clockVideoOffsets["endpoint"] ?? -1, 2.2, accuracy: 0.01)
        XCTAssertEqual(turn1Metrics?.clockVideoOffsets["pointer"] ?? -1, 2.52, accuracy: 0.01)
        XCTAssertEqual(turn1Metrics?.clockVideoOffsets["done"] ?? -1, 3.6, accuracy: 0.01)

        // Turn 2: faster text turn
        let t2 = logger.newTurn(source: "text", prompt: "滚动一下", frontmostApp: "Safari", at: anchor + 5.0)
        XCTAssertEqual(t2, 2)
        _ = logger.markClock(.endpoint, at: anchor + 5.0, explicitMs: 0.0)
        _ = logger.markClock(.feedback, at: anchor + 5.10) // 100ms
        _ = logger.markClock(.action, at: anchor + 5.25)   // 250ms
        _ = logger.markClock(.answer, at: anchor + 5.40)   // 400ms
        logger.recordFrameToModel(count: 1)
        logger.recordToolCallCount(count: 1)
        _ = logger.finishTurn(status: "completed", at: anchor + 5.60) // 600ms

        let summary = logger.sixClockSummary()
        XCTAssertEqual(summary.totalTurns, 2)
        XCTAssertEqual(summary.totalFramesToModel, 3)
        XCTAssertEqual(summary.totalToolCalls, 4)
        XCTAssertEqual(summary.endpoint.count, 2)
        XCTAssertEqual(summary.feedback.minMs ?? -1, 100.0, accuracy: 0.2)
        XCTAssertEqual(summary.feedback.maxMs ?? -1, 150.0, accuracy: 0.2)
        XCTAssertEqual(summary.feedback.avgMs ?? -1, 125.0, accuracy: 0.2)
        XCTAssertEqual(summary.pointer.count, 1)
        XCTAssertEqual(summary.pointer.p50Ms ?? -1, 320.0, accuracy: 0.2)
        XCTAssertEqual(summary.action.minMs ?? -1, 250.0, accuracy: 0.2)
        XCTAssertEqual(summary.action.maxMs ?? -1, 550.0, accuracy: 0.2)
        XCTAssertEqual(summary.answer.avgMs ?? -1, 625.0, accuracy: 0.2)
        XCTAssertEqual(summary.done.avgMs ?? -1, 1000.0, accuracy: 0.2)
        XCTAssertNotNil(summary.done.p95Ms)

        // Verify JSONL contains video_offset_sec and turn.end with 6 clocks
        let events = SessionRecorder.readEventsJSONL(from: sessionEventsURL)
        XCTAssertGreaterThanOrEqual(events.count, 6)
        for ev in events {
            XCTAssertNotNil(ev["video_offset_sec"], "Every event must record video_offset_sec")
        }
        let turnEndEvents = events.filter { ($0["name"] as? String) == "turn.end" }
        XCTAssertEqual(turnEndEvents.count, 2)
        XCTAssertEqual((turnEndEvents[0]["done_ms"] as? NSNumber)?.doubleValue ?? -1, 1400.0, accuracy: 0.2)
        XCTAssertEqual((turnEndEvents[0]["frames_to_model"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((turnEndEvents[0]["tool_calls_count"] as? NSNumber)?.intValue, 3)
    }

    func testSanitizePreservesIntegerZeroAndOneDistinctFromBooleans() throws {
        let eventsURL = tempDir.appendingPathComponent("types.jsonl")
        let logger = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("legacy2.jsonl"))
        logger.bindSessionOutput(eventsURL: eventsURL, anchorTime: 5000.0)

        logger.logToolCall(
            name: "click",
            ms: 12.0,
            ok: true,
            x: 1,
            y: 0,
            args: ["clicks": 1, "index": 0, "double": false, "confirm": true],
            result: ["ok": true, "retry_count": 0, "attempts": 1]
        )

        let raw = try String(contentsOf: eventsURL, encoding: .utf8)
        XCTAssertTrue(raw.contains("\"clicks\":1") || raw.contains("\"clicks\": 1"), "Integer 1 must not serialize as true: \(raw)")
        XCTAssertTrue(raw.contains("\"index\":0") || raw.contains("\"index\": 0"), "Integer 0 must not serialize as false: \(raw)")
        XCTAssertTrue(raw.contains("\"double\":false") || raw.contains("\"double\": false"), "Bool false must remain false: \(raw)")
        XCTAssertTrue(raw.contains("\"confirm\":true") || raw.contains("\"confirm\": true"), "Bool true must remain true: \(raw)")
    }

    // MARK: 3. QuickTime moov atom validation

    func testQuickTimeMoovAtomValidation() throws {
        let validURL = tempDir.appendingPathComponent("valid.mov")
        try makeValidQuickTimeMovData().write(to: validURL)
        XCTAssertTrue(SessionRecorder.hasValidQuickTimeMoovAtom(at: validURL))

        let ext64URL = tempDir.appendingPathComponent("valid64.mov")
        var ext64Data = Data()
        ext64Data.append(makeQuickTimeBox(type: "ftyp", payload: Data("qt  \0\0\0\0".utf8)))
        ext64Data.append(makeExtended64QuickTimeBox(type: "mdat", payload: Data(repeating: 0x11, count: 48)))
        ext64Data.append(makeQuickTimeBox(type: "moov", payload: Data(repeating: 0x22, count: 16)))
        try ext64Data.write(to: ext64URL)
        XCTAssertTrue(SessionRecorder.hasValidQuickTimeMoovAtom(at: ext64URL))

        let corruptURL = tempDir.appendingPathComponent("corrupt.mov")
        try makeCorruptQuickTimeMovData().write(to: corruptURL)
        XCTAssertFalse(SessionRecorder.hasValidQuickTimeMoovAtom(at: corruptURL))

        let emptyURL = tempDir.appendingPathComponent("empty.mov")
        try Data().write(to: emptyURL)
        XCTAssertFalse(SessionRecorder.hasValidQuickTimeMoovAtom(at: emptyURL))

        let missingURL = tempDir.appendingPathComponent("missing.mov")
        XCTAssertFalse(SessionRecorder.hasValidQuickTimeMoovAtom(at: missingURL))
    }

    // MARK: 4. Screencapture CLI arguments & lifecycle (SIGINT, timeout, corrupt cleanup, unexpected exit)

    func testScreencaptureArgumentsBuilder() {
        let withAudio = SessionRecorder.buildScreencaptureArguments(outputPath: "/tmp/rec.mov", includeAudio: true)
        XCTAssertEqual(withAudio, ["-v", "-C", "-k", "-g", "/tmp/rec.mov"])

        let withoutAudio = SessionRecorder.buildScreencaptureArguments(outputPath: "/tmp/rec.mov", includeAudio: false)
        XCTAssertEqual(withoutAudio, ["-v", "-C", "-k", "/tmp/rec.mov"])

        let withDisplay = SessionRecorder.buildScreencaptureArguments(outputPath: "/tmp/rec.mov", includeAudio: true, displayIndex: 2)
        XCTAssertEqual(withDisplay, ["-v", "-C", "-k", "-g", "-D", "2", "/tmp/rec.mov"])
    }

    func testRecorderGracefulSIGINTStopWritesValidMoov() throws {
        let cfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1", "SKYDIVE_RECORD_AUDIO": "1"])
        let telemetry = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg3.jsonl"))
        let mockHandle = MockRecordingProcessHandle(pid: 9001)

        let capturedExecutable = LockedBox<String?>(nil)
        let capturedArgs = LockedBox<[String]>([])

        let recorder = SessionRecorder(
            config: cfg,
            telemetry: telemetry,
            baseDirectory: tempDir,
            sessionId: "abc12345",
            backend: "Azure Voice Live",
            grounder: "gpt-5.4",
            allowInTestEnvironment: true,
            gracefulStopTimeout: 1.0,
            processLauncher: { exe, args in
                capturedExecutable.value = exe
                capturedArgs.value = args
                let outURL = URL(fileURLWithPath: args.last!)
                mockHandle.onInterruptHook = {
                    try? makeValidQuickTimeMovData().write(to: outURL)
                }
                return mockHandle
            },
            screenPermissionCheck: { true },
            micPermissionCheck: { true },
            headlessCheck: { false }
        )

        XCTAssertTrue(recorder.sessionDir.lastPathComponent.hasPrefix("session-"))
        XCTAssertTrue(recorder.sessionDir.lastPathComponent.hasSuffix("-abc12345"))

        let startStatus = recorder.startRecording()
        XCTAssertEqual(startStatus, .recording)
        XCTAssertTrue(recorder.isRecording)
        XCTAssertEqual(capturedExecutable.value, SessionRecorder.screencapturePath)
        XCTAssertEqual(capturedArgs.value, ["-v", "-C", "-k", "-g", recorder.recordingURL.path])

        let stopRes = recorder.stopRecording()
        XCTAssertEqual(mockHandle.receivedSignals, ["SIGINT"])
        XCTAssertEqual(stopRes.status, .stopped)
        XCTAssertTrue(stopRes.graceful)
        XCTAssertTrue(stopRes.moovValid)
        XCTAssertGreaterThan(stopRes.fileSizeBytes, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.recordingURL.path))

        // Idempotent second stop returns cached result without re-signaling
        let stopRes2 = recorder.stopRecording()
        XCTAssertEqual(stopRes2.status, .stopped)
        XCTAssertEqual(mockHandle.receivedSignals, ["SIGINT"])
    }

    func testRecorderTimeoutEscalationCleansUpCorruptedMov() throws {
        let cfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1", "SKYDIVE_RECORD_AUDIO": "0"])
        let telemetry = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg4.jsonl"))
        let mockHandle = MockRecordingProcessHandle(pid: 9002)
        mockHandle.exitOnInterrupt = false
        mockHandle.exitOnTerminate = false
        mockHandle.exitOnKill = true

        let recorder = SessionRecorder(
            config: cfg,
            telemetry: telemetry,
            baseDirectory: tempDir,
            sessionId: "timeout1",
            allowInTestEnvironment: true,
            gracefulStopTimeout: 0.1,
            processLauncher: { _, args in
                let outURL = URL(fileURLWithPath: args.last!)
                // Simulate an unfinalized/corrupted mov without moov atom
                try? makeCorruptQuickTimeMovData().write(to: outURL)
                return mockHandle
            },
            screenPermissionCheck: { true },
            micPermissionCheck: { false },
            headlessCheck: { false }
        )

        XCTAssertEqual(recorder.startRecording(), .recording)
        let stopRes = recorder.stopRecording()

        XCTAssertEqual(mockHandle.receivedSignals, ["SIGINT", "SIGTERM", "SIGKILL"])
        XCTAssertFalse(stopRes.graceful)
        XCTAssertFalse(stopRes.moovValid)
        XCTAssertEqual(stopRes.status, .failed)
        XCTAssertEqual(stopRes.reason, "corrupted_or_unfinalized_mov")
        XCTAssertNil(stopRes.outputPath)
        XCTAssertEqual(stopRes.fileSizeBytes, 0)
        // Must NEVER leave a corrupted .mov file behind on disk
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.recordingURL.path))
    }

    func testRecorderUnexpectedProcessExitLogsError() {
        let cfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1"])
        let telemetry = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg5.jsonl"))
        let mockHandle = MockRecordingProcessHandle(pid: 9003)

        let recorder = SessionRecorder(
            config: cfg,
            telemetry: telemetry,
            baseDirectory: tempDir,
            sessionId: "crash01",
            allowInTestEnvironment: true,
            processLauncher: { _, _ in mockHandle },
            screenPermissionCheck: { true },
            micPermissionCheck: { false },
            headlessCheck: { false }
        )

        XCTAssertEqual(recorder.startRecording(), .recording)
        mockHandle.simulateUnexpectedExit(status: 2)

        XCTAssertEqual(recorder.recordingStatus, .failed)
        XCTAssertFalse(recorder.isRecording)
        XCTAssertTrue(recorder.skipReason?.contains("status=2") == true)

        let events = SessionRecorder.readEventsJSONL(from: recorder.eventsURL)
        XCTAssertTrue(events.contains(where: { ($0["name"] as? String) == "record.error" }))
    }

    // MARK: 5. Graceful degradation checks

    func testRecorderGracefulDegradationPaths() {
        // 1) Disabled via SKYDIVE_AUTO_RECORD=0
        let disabledCfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "0"])
        let rDisabled = SessionRecorder(
            config: disabledCfg,
            baseDirectory: tempDir,
            sessionId: "deg1",
            allowInTestEnvironment: true,
            screenPermissionCheck: { true },
            headlessCheck: { false }
        )
        XCTAssertEqual(rDisabled.startRecording(), .skipped)
        XCTAssertEqual(rDisabled.skipReason, "disabled_by_config")

        // 2) Disabled via explicit override
        let enabledCfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1"])
        let rOverride = SessionRecorder(
            config: enabledCfg,
            baseDirectory: tempDir,
            sessionId: "deg2",
            recordingEnabledOverride: false,
            allowInTestEnvironment: true,
            screenPermissionCheck: { true },
            headlessCheck: { false }
        )
        XCTAssertEqual(rOverride.startRecording(), .skipped)
        XCTAssertEqual(rOverride.skipReason, "disabled_by_override")

        // 3) Under XCTest without allowInTestEnvironment / processLauncher -> must NEVER launch real screencapture
        let rTestEnv = SessionRecorder(
            config: enabledCfg,
            baseDirectory: tempDir,
            sessionId: "deg3",
            allowInTestEnvironment: false,
            screenPermissionCheck: { true },
            headlessCheck: { false }
        )
        XCTAssertEqual(rTestEnv.startRecording(), .skipped)
        XCTAssertEqual(rTestEnv.skipReason, "test_environment")

        // 4) Headless environment
        let rHeadless = SessionRecorder(
            config: enabledCfg,
            baseDirectory: tempDir,
            sessionId: "deg4",
            allowInTestEnvironment: true,
            screenPermissionCheck: { true },
            headlessCheck: { true }
        )
        XCTAssertEqual(rHeadless.startRecording(), .skipped)
        XCTAssertEqual(rHeadless.skipReason, "headless_environment")

        // 5) Missing Screen Recording permission
        let rNoPerm = SessionRecorder(
            config: enabledCfg,
            baseDirectory: tempDir,
            sessionId: "deg5",
            allowInTestEnvironment: true,
            screenPermissionCheck: { false },
            headlessCheck: { false }
        )
        XCTAssertEqual(rNoPerm.startRecording(), .skipped)
        XCTAssertEqual(rNoPerm.skipReason, "missing_screen_recording_permission")

        // 6) Mic permission denied gracefully omits -g while still recording video
        let capturedArgs = LockedBox<[String]>([])
        let mockHandle = MockRecordingProcessHandle(pid: 9010)
        let rNoMic = SessionRecorder(
            config: EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1", "SKYDIVE_RECORD_AUDIO": "1"]),
            baseDirectory: tempDir,
            sessionId: "deg6",
            allowInTestEnvironment: true,
            processLauncher: { _, args in
                capturedArgs.value = args
                return mockHandle
            },
            screenPermissionCheck: { true },
            micPermissionCheck: { false },
            headlessCheck: { false }
        )
        XCTAssertEqual(rNoMic.startRecording(), .recording)
        XCTAssertFalse(capturedArgs.value.contains("-g"))
        _ = rNoMic.stopRecording()
    }

    // MARK: 6. Step frames, summary.json & report.html generation and structural verification

    func testSummaryJSONAndReportHTMLGenerationAndIntegrity() throws {
        let cfg = EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1", "SKYDIVE_RECORD_AUDIO": "1"])
        let telemetry = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg6.jsonl"))
        let mockHandle = MockRecordingProcessHandle(pid: 9020)

        let recorder = SessionRecorder(
            config: cfg,
            telemetry: telemetry,
            baseDirectory: tempDir,
            sessionId: "rep001",
            backend: "Azure Voice Live",
            grounder: "gpt-5.4",
            allowInTestEnvironment: true,
            processLauncher: { _, args in
                let outURL = URL(fileURLWithPath: args.last!)
                mockHandle.onInterruptHook = {
                    try? makeValidQuickTimeMovData().write(to: outURL)
                }
                return mockHandle
            },
            screenPermissionCheck: { true },
            micPermissionCheck: { true },
            headlessCheck: { false }
        )

        XCTAssertEqual(recorder.startRecording(), .recording)
        let anchor = recorder.recordingAnchorTime

        // Populate rich blackbox events across all 6 filter categories (Speech / Tool / Grounding / Screen / Error / WS)
        telemetry.logSessionStart(backend: "Azure Voice Live")
        telemetry.logWSEvent(direction: "recv", eventType: "ws.connect", fields: ["detail": "Voice Live"])
        _ = telemetry.newTurn(
            source: "voice",
            prompt: "打开计算器 </script><img src=x onerror=alert(1)>",
            frontmostApp: "Finder",
            at: anchor + 0.5
        )
        _ = telemetry.markClock(.endpoint, at: anchor + 0.5, explicitMs: 120.0)
        telemetry.logUserInput(source: "voice", text: "打开计算器 </script><img src=x onerror=alert(1)>", isFinal: true)
        _ = telemetry.markClock(.feedback, at: anchor + 0.72)

        telemetry.logPointer(kind: "cursor", x: 420, y: 280, label: "Calculator", at: anchor + 0.90)
        telemetry.logGrounding(
            target: "Calculator",
            source: "vision-ocr",
            ms: 48.5,
            ok: true,
            x: 420,
            y: 280,
            imgX: 600,
            imgY: 400,
            candidates: [["tier": "ocr", "text": "Calculator", "score": 98.0, "img_x": 600, "img_y": 400]],
            frontmostApp: "Finder",
            dockBlocked: true
        )
        telemetry.logDockIntercept(target: "Calculator", blockedCount: 1, chosenInActiveWindow: true, x: 420, y: 885)
        telemetry.logFocusCheck(beforeApp: "Finder", afterApp: "Finder", unexpectedSwitch: false, dockStrip: false, target: "Calculator", x: 420, y: 280)

        let tinyJPEG = makeTinyJPEG()
        let preFrame = recorder.saveStepFrame(
            step: 1,
            phase: .pre,
            jpegData: tinyJPEG,
            action: "click",
            videoOffsetSec: 1.05,
            clickX: 600,
            clickY: 400,
            imageWidth: 1200,
            imageHeight: 800
        )
        let postFrame = recorder.saveStepFrame(
            step: 1,
            phase: .post,
            jpegData: tinyJPEG,
            action: "click",
            videoOffsetSec: 1.35
        )
        XCTAssertEqual(preFrame?.relativePath, "frames/step-001-pre.jpg")
        XCTAssertEqual(postFrame?.relativePath, "frames/step-001-post.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.framesDir.appendingPathComponent("step-001-pre.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.framesDir.appendingPathComponent("step-001-post.jpg").path))

        telemetry.logScreenChanged(step: 1, action: "click", changed: true, preFrame: "frames/step-001-pre.jpg", postFrame: "frames/step-001-post.jpg")
        telemetry.logToolCall(
            name: "click",
            ms: 165.4,
            ok: true,
            source: "vision-ocr",
            x: 420,
            y: 280,
            screenChanged: true,
            frontmostApp: "Calculator",
            target: "Calculator",
            callID: "call_001",
            step: 1,
            args: ["target": "Calculator"],
            result: ["ok": true, "screen_changed": true],
            beforeApp: "Finder",
            preFrame: "frames/step-001-pre.jpg",
            postFrame: "frames/step-001-post.jpg",
            imgX: 600,
            imgY: 400,
            imageWidth: 1200,
            imageHeight: 800
        )
        telemetry.recordFrameToModel(count: 1)
        telemetry.logError("simulated transient warning", context: "test")
        telemetry.logAssistantFirstToken("已经打开了", at: anchor + 1.50)
        telemetry.logAssistantReply("已经为你打开了计算器。")
        _ = telemetry.finishTurn(status: "completed", at: anchor + 1.90)

        let artifacts = recorder.finalize(outcome: "completed")

        // Verify all expected session artifacts exist
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifacts.recordingURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifacts.eventsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifacts.summaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: artifacts.reportURL.path))

        // Verify summary.json decodes cleanly with 6-clock stats and tool summary
        let summaryData = try Data(contentsOf: artifacts.summaryURL)
        let decodedSummary = try JSONDecoder().decode(SessionSummary.self, from: summaryData)
        XCTAssertEqual(decodedSummary.sessionId, "rep001")
        XCTAssertEqual(decodedSummary.outcome, "completed")
        XCTAssertEqual(decodedSummary.recordingStatus, .stopped)
        XCTAssertTrue(decodedSummary.recordingMoovValid)
        XCTAssertEqual(decodedSummary.sixClocks.totalTurns, 1)
        XCTAssertEqual(decodedSummary.sixClocks.totalFramesToModel, 1)
        XCTAssertEqual(decodedSummary.sixClocks.totalToolCalls, 1)
        XCTAssertNotNil(decodedSummary.sixClocks.endpoint.p50Ms)
        XCTAssertNotNil(decodedSummary.sixClocks.feedback.p50Ms)
        XCTAssertNotNil(decodedSummary.sixClocks.pointer.p50Ms)
        XCTAssertNotNil(decodedSummary.sixClocks.action.p50Ms)
        XCTAssertNotNil(decodedSummary.sixClocks.answer.p50Ms)
        XCTAssertNotNil(decodedSummary.sixClocks.done.p50Ms)
        XCTAssertEqual(decodedSummary.toolSummary.count, 1)
        XCTAssertEqual(decodedSummary.toolSummary.first?.name, "click")
        XCTAssertEqual(decodedSummary.frames.count, 2)
        XCTAssertEqual(decodedSummary.errorCount, 1)
        XCTAssertEqual(decodedSummary.dockInterceptCount, 1)

        // Verify report.html offline self-contained structure & interactive video linkage
        let html = try String(contentsOf: artifacts.reportURL, encoding: .utf8)
        XCTAssertTrue(html.hasPrefix("<!DOCTYPE html>"))
        XCTAssertTrue(html.contains("<video id=\"session-video\" src=\"recording.mov\" controls"))
        XCTAssertTrue(html.contains("video_offset_sec"))
        XCTAssertTrue(html.contains("video.currentTime"))
        XCTAssertTrue(html.contains("data-clock=\"endpoint\""))
        XCTAssertTrue(html.contains("data-clock=\"feedback\""))
        XCTAssertTrue(html.contains("data-clock=\"pointer\""))
        XCTAssertTrue(html.contains("data-clock=\"action\""))
        XCTAssertTrue(html.contains("data-clock=\"answer\""))
        XCTAssertTrue(html.contains("data-clock=\"done\""))
        XCTAssertTrue(html.contains("frames_to_model"))
        XCTAssertTrue(html.contains("tool_calls_count"))
        XCTAssertTrue(html.contains("frames/step-001-pre.jpg"))
        XCTAssertTrue(html.contains("frames/step-001-post.jpg"))
        XCTAssertTrue(html.contains("'Speech'"))
        XCTAssertTrue(html.contains("'Tool'"))
        XCTAssertTrue(html.contains("'Grounding'"))
        XCTAssertTrue(html.contains("'Screen'"))
        XCTAssertTrue(html.contains("'Error'"))
        XCTAssertTrue(html.contains("'WS'"))
        // Verify zero external CDN dependencies
        XCTAssertFalse(html.contains("https://"))
        XCTAssertFalse(html.contains("http://"))
        // Verify script-tag injection is safely escaped inside inline JSON
        XCTAssertFalse(html.contains("</script><img src=x onerror=alert(1)>"))

        // Verify category classification helper covers every required category
        XCTAssertEqual(SessionReportBuilder.category(for: "user.input", event: [:]).rawValue, "Speech")
        XCTAssertEqual(SessionReportBuilder.category(for: "action.exec", event: [:]).rawValue, "Tool")
        XCTAssertEqual(SessionReportBuilder.category(for: "ground", event: [:]).rawValue, "Grounding")
        XCTAssertEqual(SessionReportBuilder.category(for: "guard.dock_intercept", event: [:]).rawValue, "Screen")
        XCTAssertEqual(SessionReportBuilder.category(for: "screen.changed", event: [:]).rawValue, "Screen")
        XCTAssertEqual(SessionReportBuilder.category(for: "error", event: [:]).rawValue, "Error")
        XCTAssertEqual(SessionReportBuilder.category(for: "ws.send", event: [:]).rawValue, "WS")
    }

    // MARK: 7. AgentSession integration & test-mode protection

    @MainActor
    func testAgentSessionDefaultsToNoRealScreencaptureUnderTests() async throws {
        let state = AppState()
        let transport = RecorderTestMockTransport()
        let logger = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg7.jsonl"))
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_AUTO_RECORD": "1"]),
            realtime: transport,
            telemetry: logger,
            captureFrameHook: { _ in makeMockCapturedFrame() }
        )

        session.submitTextPrompt("测试不启动真实录屏")
        try await Task.sleep(nanoseconds: 80_000_000)

        XCTAssertNil(session.activeSessionRecorder, "Under XCTest, AgentSession must not spawn a real screencapture recorder by default")
        XCTAssertFalse(state.isRecording)
        session.shutdown()
    }

    @MainActor
    func testAgentSessionFullLifecycleWithInjectedRecorderGeneratesArtifacts() async throws {
        let state = AppState()
        let transport = RecorderTestMockTransport()
        let logger = TelemetryLogger(keepTextOverride: true, eventsFileURL: tempDir.appendingPathComponent("leg8.jsonl"))
        let mockHandle = MockRecordingProcessHandle(pid: 9099)
        let baseDir = tempDir!

        let createdRecorder = LockedBox<SessionRecorder?>(nil)
        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_BACKEND": "voicelive", "SKYDIVE_AUTO_RECORD": "1", "SKYDIVE_RECORD_AUDIO": "1"]),
            realtime: transport,
            telemetry: logger,
            recorderFactory: { cfg, tel in
                let rec = SessionRecorder(
                    config: cfg,
                    telemetry: tel,
                    baseDirectory: baseDir,
                    sessionId: "e2e01",
                    backend: "MockRealtime",
                    grounder: "mock-vlm",
                    allowInTestEnvironment: true,
                    processLauncher: { _, args in
                        let outURL = URL(fileURLWithPath: args.last!)
                        mockHandle.onInterruptHook = {
                            try? makeValidQuickTimeMovData().write(to: outURL)
                        }
                        return mockHandle
                    },
                    screenPermissionCheck: { true },
                    micPermissionCheck: { true },
                    headlessCheck: { false }
                )
                createdRecorder.value = rec
                return rec
            },
            captureFrameHook: { _ in makeMockCapturedFrame(fillRed: 0.4) },
            testToolHook: { name, _ in
                ["ok": true, "tool": name, "screen_changed": true, "frontmost_app": "Notes"]
            }
        )

        // Start a text turn -> launches injected SessionRecorder, logs endpoint & frame_to_model
        session.submitTextPrompt("帮我在备忘录里点新建")
        try await Task.sleep(nanoseconds: 80_000_000)

        guard let recorder = createdRecorder.value else {
            XCTFail("Expected recorderFactory to be invoked on session start")
            return
        }
        XCTAssertTrue(state.isRecording)
        XCTAssertEqual(state.activeSessionDir, recorder.sessionDir.path)

        // Emit a tool call -> responseDone triggers follow-up response.create -> assistant reply + final responseDone
        await transport.emit(.functionCall(callID: "call_e2e_1", name: "click", argumentsJSON: "{\"target\":\"新建\"}"))
        try await Task.sleep(nanoseconds: 120_000_000)
        await transport.emit(.responseDone) // closes tool-call response and triggers follow-up response
        try await Task.sleep(nanoseconds: 60_000_000)
        await transport.emit(.assistantTextDelta("好的，"))
        await transport.emit(.assistantTextDone("好的，已经点击新建。"))
        await transport.emit(.responseDone)
        try await Task.sleep(nanoseconds: 80_000_000)

        // Live report should already be generated after turn completion
        XCTAssertEqual(state.lastSessionReportURL, recorder.reportURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.reportURL.path))

        // Shutdown finalizes recording cleanly via SIGINT and regenerates final summary + report
        session.shutdown()
        XCTAssertFalse(state.isRecording)
        XCTAssertEqual(mockHandle.receivedSignals, ["SIGINT"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.recordingURL.path))
        XCTAssertTrue(SessionRecorder.hasValidQuickTimeMoovAtom(at: recorder.recordingURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.eventsURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.summaryURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: recorder.reportURL.path))

        let summaryData = try Data(contentsOf: recorder.summaryURL)
        let summary = try JSONDecoder().decode(SessionSummary.self, from: summaryData)
        XCTAssertEqual(summary.recordingStatus, .stopped)
        XCTAssertTrue(summary.recordingMoovValid)
        XCTAssertEqual(summary.sixClocks.totalTurns, 1)
        XCTAssertGreaterThanOrEqual(summary.sixClocks.totalFramesToModel, 1)
        XCTAssertGreaterThanOrEqual(summary.sixClocks.totalToolCalls, 1)
        XCTAssertNotNil(summary.sixClocks.endpoint.p50Ms)
        XCTAssertNotNil(summary.sixClocks.feedback.p50Ms)
        XCTAssertNotNil(summary.sixClocks.action.p50Ms)
        XCTAssertNotNil(summary.sixClocks.answer.p50Ms)
        XCTAssertNotNil(summary.sixClocks.done.p50Ms)

        let reportHTML = try String(contentsOf: recorder.reportURL, encoding: .utf8)
        XCTAssertTrue(reportHTML.contains("<video id=\"session-video\" src=\"recording.mov\" controls"))
        XCTAssertTrue(reportHTML.contains("video_offset_sec"))
        XCTAssertTrue(reportHTML.contains("click"))
    }
}
