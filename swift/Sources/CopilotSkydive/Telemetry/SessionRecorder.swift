import AVFoundation
import CoreGraphics
import Darwin
import Foundation

public enum StepFramePhase: String, Codable, Sendable {
    case pre
    case post
}

public struct RecordedFrame: Codable, Equatable, Sendable {
    public let step: Int
    public let phase: String
    public let relativePath: String
    public let timestamp: Double
    public let videoOffsetSec: Double
    public let action: String
    public let byteCount: Int
    public let clickX: Int?
    public let clickY: Int?
    public let imageWidth: Int?
    public let imageHeight: Int?

    enum CodingKeys: String, CodingKey {
        case step
        case phase
        case relativePath = "relative_path"
        case timestamp
        case videoOffsetSec = "video_offset_sec"
        case action
        case byteCount = "byte_count"
        case clickX = "click_x"
        case clickY = "click_y"
        case imageWidth = "image_width"
        case imageHeight = "image_height"
    }

    public init(
        step: Int,
        phase: String,
        relativePath: String,
        timestamp: Double,
        videoOffsetSec: Double,
        action: String,
        byteCount: Int,
        clickX: Int? = nil,
        clickY: Int? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil
    ) {
        self.step = step
        self.phase = phase
        self.relativePath = relativePath
        self.timestamp = timestamp
        self.videoOffsetSec = videoOffsetSec
        self.action = action
        self.byteCount = byteCount
        self.clickX = clickX
        self.clickY = clickY
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
    }
}

public enum RecordingStatus: String, Codable, Equatable, Sendable {
    case idle
    case recording
    case stopped
    case skipped
    case failed
}

public struct RecordingStopResult: Codable, Equatable, Sendable {
    public let status: RecordingStatus
    public let outputPath: String?
    public let durationSec: Double
    public let fileSizeBytes: Int64
    public let exitStatus: Int32?
    public let moovValid: Bool
    public let graceful: Bool
    public let reason: String?

    enum CodingKeys: String, CodingKey {
        case status
        case outputPath = "output_path"
        case durationSec = "duration_sec"
        case fileSizeBytes = "file_size_bytes"
        case exitStatus = "exit_status"
        case moovValid = "moov_valid"
        case graceful
        case reason
    }
}

public struct ToolCallSummaryItem: Codable, Equatable, Sendable {
    public let name: String
    public let count: Int
    public let okCount: Int
    public let errorCount: Int
    public let avgMs: Double
    public let maxMs: Double

    enum CodingKeys: String, CodingKey {
        case name
        case count
        case okCount = "ok_count"
        case errorCount = "error_count"
        case avgMs = "avg_ms"
        case maxMs = "max_ms"
    }
}

public struct SessionSummary: Codable, Equatable, Sendable {
    public let sessionId: String
    public let sessionDir: String
    public let startedAt: String
    public let endedAt: String
    public let durationSec: Double
    public let backend: String
    public let grounder: String?
    public let outcome: String
    public let recordingStatus: RecordingStatus
    public let recordingFile: String
    public let recordingWithAudio: Bool
    public let recordingFileSizeBytes: Int64
    public let recordingMoovValid: Bool
    public let recordingSkipReason: String?
    public let sixClocks: SixClockSummary
    public let toolSummary: [ToolCallSummaryItem]
    public let frames: [RecordedFrame]
    public let totalEvents: Int
    public let errorCount: Int
    public let interruptCount: Int
    public let dockInterceptCount: Int

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case sessionDir = "session_dir"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case durationSec = "duration_sec"
        case backend
        case grounder
        case outcome
        case recordingStatus = "recording_status"
        case recordingFile = "recording_file"
        case recordingWithAudio = "recording_with_audio"
        case recordingFileSizeBytes = "recording_file_size_bytes"
        case recordingMoovValid = "recording_moov_valid"
        case recordingSkipReason = "recording_skip_reason"
        case sixClocks = "six_clocks"
        case toolSummary = "tool_summary"
        case frames
        case totalEvents = "total_events"
        case errorCount = "error_count"
        case interruptCount = "interrupt_count"
        case dockInterceptCount = "dock_intercept_count"
    }
}

public struct SessionArtifacts: Equatable, Sendable {
    public let sessionDir: URL
    public let recordingURL: URL
    public let eventsURL: URL
    public let framesDir: URL
    public let summaryURL: URL
    public let reportURL: URL
}

/// Process abstraction so `SessionRecorder` uses real `/usr/sbin/screencapture` in production
/// and deterministic mock processes in unit tests without spawning macOS capture dialogs.
public protocol RecordingProcessHandle: AnyObject, Sendable {
    var isRunning: Bool { get }
    var processIdentifier: Int32 { get }
    var terminationStatus: Int32 { get }
    var onUnexpectedExit: (@Sendable (Int32) -> Void)? { get set }
    func sendInterrupt()
    func sendTerminate()
    func sendKill()
    func waitUntilExit(timeout: TimeInterval) -> Bool
}

public final class FoundationRecordingProcessHandle: RecordingProcessHandle, @unchecked Sendable {
    private let process: Process
    private let exitSemaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var hasExited = false
    private var recordedStatus: Int32 = 0
    private var stopExpected = false
    private var unexpectedExitHandler: (@Sendable (Int32) -> Void)?

    public var isRunning: Bool {
        lock.lock()
        let exited = hasExited
        lock.unlock()
        if exited { return false }
        return process.isRunning
    }

    public var processIdentifier: Int32 {
        process.processIdentifier
    }

    public var terminationStatus: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return hasExited ? recordedStatus : process.terminationStatus
    }

    public var onUnexpectedExit: (@Sendable (Int32) -> Void)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unexpectedExitHandler
        }
        set {
            lock.lock()
            unexpectedExitHandler = newValue
            lock.unlock()
        }
    }

    public static func launch(executablePath: String, arguments: [String]) throws -> FoundationRecordingProcessHandle {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        let handle = FoundationRecordingProcessHandle(process: proc)
        proc.terminationHandler = { [weak handle] finished in
            guard let handle else { return }
            handle.handleTermination(status: finished.terminationStatus)
        }
        try proc.run()
        return handle
    }

    private init(process: Process) {
        self.process = process
    }

    private func handleTermination(status: Int32) {
        lock.lock()
        let alreadyExited = hasExited
        hasExited = true
        recordedStatus = status
        let expected = stopExpected
        let callback = unexpectedExitHandler
        lock.unlock()

        if !alreadyExited {
            exitSemaphore.signal()
            if !expected {
                callback?(status)
            }
        }
    }

    public func sendInterrupt() {
        lock.lock()
        stopExpected = true
        let exited = hasExited
        lock.unlock()
        guard !exited, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGINT)
        }
    }

    public func sendTerminate() {
        lock.lock()
        stopExpected = true
        let exited = hasExited
        lock.unlock()
        guard !exited, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGTERM)
        }
    }

    public func sendKill() {
        lock.lock()
        stopExpected = true
        let exited = hasExited
        lock.unlock()
        guard !exited, process.isRunning else { return }
        let pid = process.processIdentifier
        if pid > 0 {
            _ = Darwin.kill(pid, SIGKILL)
        }
    }

    public func waitUntilExit(timeout: TimeInterval) -> Bool {
        lock.lock()
        if hasExited {
            lock.unlock()
            return true
        }
        lock.unlock()

        let result = exitSemaphore.wait(timeout: .now() + max(0.01, timeout))
        if result == .success {
            // Re-signal so any subsequent wait returns immediately
            exitSemaphore.signal()
            return true
        }
        lock.lock()
        let exited = hasExited
        lock.unlock()
        return exited || !process.isRunning
    }
}

/// Manages per-session automatic macOS screen recording (`screencapture -v -C -k [-g]`),
/// unified session directory layout, step frame capture (`frames/step-NNN-{pre,post}.jpg`),
/// graceful `SIGINT` finalization with QuickTime `moov` atom validation, and `summary.json` / `report.html` output.
public final class SessionRecorder: @unchecked Sendable {
    public typealias ProcessLauncher = @Sendable (_ executablePath: String, _ arguments: [String]) throws -> RecordingProcessHandle

    public static let screencapturePath = "/usr/sbin/screencapture"

    public let sessionId: String
    public let sessionDir: URL
    public let recordingURL: URL
    public let eventsURL: URL
    public let framesDir: URL
    public let summaryURL: URL
    public let reportURL: URL
    public let backend: String
    public let grounder: String?

    private let config: EnvConfig
    private let telemetry: TelemetryLogger?
    private let recordingEnabledOverride: Bool?
    private let allowInTestEnvironment: Bool
    private let gracefulStopTimeout: TimeInterval
    private let processLauncher: ProcessLauncher?
    private let screenPermissionCheck: @Sendable () -> Bool
    private let micPermissionCheck: @Sendable () -> Bool
    private let headlessCheck: @Sendable () -> Bool

    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.copilot.skydive.recorder.io", qos: .utility)
    private let createdAtDate: Date
    private let createdAtMonotonic: CFAbsoluteTime
    private var recordingAnchorMonotonic: CFAbsoluteTime
    private var activeHandle: RecordingProcessHandle?
    private var status: RecordingStatus = .idle
    private var skipOrFailureReason: String?
    private var recordedWithAudio = false
    private var lastStopResult: RecordingStopResult?
    private var frames: [RecordedFrame] = []
    private var finalized = false

    public init(
        config: EnvConfig = .shared,
        telemetry: TelemetryLogger? = nil,
        baseDirectory: URL? = nil,
        sessionId: String? = nil,
        backend: String? = nil,
        grounder: String? = nil,
        recordingEnabledOverride: Bool? = nil,
        allowInTestEnvironment: Bool = false,
        gracefulStopTimeout: TimeInterval = 5.0,
        bindTelemetry: Bool = true,
        processLauncher: ProcessLauncher? = nil,
        screenPermissionCheck: @escaping @Sendable () -> Bool = { CGPreflightScreenCaptureAccess() },
        micPermissionCheck: @escaping @Sendable () -> Bool = {
            AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        },
        headlessCheck: @escaping @Sendable () -> Bool = { CGMainDisplayID() == 0 }
    ) {
        self.config = config
        self.telemetry = telemetry
        self.backend = backend ?? config.backend
        self.grounder = grounder
        self.recordingEnabledOverride = recordingEnabledOverride
        self.allowInTestEnvironment = allowInTestEnvironment
        self.gracefulStopTimeout = max(0.1, gracefulStopTimeout)
        self.processLauncher = processLauncher
        self.screenPermissionCheck = screenPermissionCheck
        self.micPermissionCheck = micPermissionCheck
        self.headlessCheck = headlessCheck

        let now = Date()
        let monotonic = CFAbsoluteTimeGetCurrent()
        self.createdAtDate = now
        self.createdAtMonotonic = monotonic
        self.recordingAnchorMonotonic = monotonic

        let resolvedShortID: String = {
            if let explicit = sessionId, !explicit.isEmpty { return explicit }
            return String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))
        }()
        self.sessionId = resolvedShortID

        let baseDir = baseDirectory ?? Self.defaultLogsBaseDirectory(config: config)
        let folderName = Self.makeSessionFolderName(date: now, shortID: resolvedShortID)
        let sDir = baseDir.appendingPathComponent(folderName, isDirectory: true)
        let fDir = sDir.appendingPathComponent("frames", isDirectory: true)

        self.sessionDir = sDir
        self.framesDir = fDir
        self.recordingURL = sDir.appendingPathComponent("recording.mov")
        self.eventsURL = sDir.appendingPathComponent("events.jsonl")
        self.summaryURL = sDir.appendingPathComponent("summary.json")
        self.reportURL = sDir.appendingPathComponent("report.html")

        try? FileManager.default.createDirectory(at: fDir, withIntermediateDirectories: true)

        if bindTelemetry, let telemetry {
            telemetry.bindSessionOutput(eventsURL: self.eventsURL, anchorTime: monotonic, resetSessionMetrics: true)
        }
    }

    deinit {
        if activeHandle != nil {
            _ = stopRecording()
        }
    }

    // MARK: - Static Utilities

    public static func defaultLogsBaseDirectory(config: EnvConfig = .shared) -> URL {
        if let custom = config.recordDir, !custom.isEmpty {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Desktop/copilot-skydive-logs", isDirectory: true)
    }

    public static func makeSessionFolderName(date: Date = Date(), shortID: String) -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        return "session-\(df.string(from: date))-\(shortID)"
    }

    public static func buildScreencaptureArguments(
        outputPath: String,
        includeAudio: Bool,
        displayIndex: Int? = nil
    ) -> [String] {
        var args = ["-v", "-C", "-k"]
        if includeAudio {
            args.append("-g")
        }
        if let displayIndex, displayIndex >= 1 {
            args.append("-D")
            args.append("\(displayIndex)")
        }
        args.append(outputPath)
        return args
    }

    public static func isRunningUnderTests() -> Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        if NSClassFromString("XCTestCase") != nil {
            return true
        }
        return false
    }

    /// Walks top-level QuickTime / ISO-BMFF boxes to verify a finalized `moov` atom exists.
    public static func hasValidQuickTimeMoovAtom(at url: URL) -> Bool {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let fileSize = (attrs[.size] as? NSNumber)?.uint64Value,
              fileSize >= 16,
              let fh = try? FileHandle(forReadingFrom: url) else {
            return false
        }
        defer { try? fh.close() }

        var offset: UInt64 = 0
        var iterations = 0
        while offset + 8 <= fileSize && iterations < 128 {
            iterations += 1
            do {
                try fh.seek(toOffset: offset)
                guard let header = try fh.read(upToCount: 8), header.count == 8 else { break }
                let rawSize = UInt64(header[0]) << 24 | UInt64(header[1]) << 16 | UInt64(header[2]) << 8 | UInt64(header[3])
                let boxType = String(bytes: header[4..<8], encoding: .ascii) ?? ""
                if boxType == "moov" {
                    return true
                }
                let boxSize: UInt64
                if rawSize == 0 {
                    // Box extends to end of file
                    break
                } else if rawSize == 1 {
                    guard offset + 16 <= fileSize,
                          let ext = try fh.read(upToCount: 8), ext.count == 8 else { break }
                    let bigSize = ext.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    guard bigSize >= 16 else { break }
                    boxSize = bigSize
                } else {
                    guard rawSize >= 8 else { break }
                    boxSize = rawSize
                }
                if offset > fileSize - boxSize { break }
                offset += boxSize
            } catch {
                break
            }
        }
        return false
    }

    // MARK: - Accessors

    public var recordingStatus: RecordingStatus {
        lock.lock()
        defer { lock.unlock() }
        return status
    }

    public var skipReason: String? {
        lock.lock()
        defer { lock.unlock() }
        return skipOrFailureReason
    }

    public var recordingAnchorTime: CFAbsoluteTime {
        lock.lock()
        defer { lock.unlock() }
        return recordingAnchorMonotonic
    }

    public var isRecording: Bool {
        lock.lock()
        let active = (status == .recording) && (activeHandle?.isRunning ?? false)
        lock.unlock()
        return active
    }

    public var recordedFramesSnapshot: [RecordedFrame] {
        lock.lock()
        defer { lock.unlock() }
        return frames
    }

    // MARK: - Recording Lifecycle

    @discardableResult
    public func startRecording() -> RecordingStatus {
        lock.lock()
        if status == .recording {
            lock.unlock()
            return .recording
        }
        lock.unlock()

        if let reason = evaluateSkipReason() {
            lock.lock()
            status = .skipped
            skipOrFailureReason = reason
            lock.unlock()
            telemetry?.logEvent("record.skipped", fields: ["reason": reason])
            return .skipped
        }

        let includeAudio = config.recordAudio && micPermissionCheck()
        let args = Self.buildScreencaptureArguments(outputPath: recordingURL.path, includeAudio: includeAudio)

        do {
            let handle: RecordingProcessHandle
            if let launcher = processLauncher {
                handle = try launcher(Self.screencapturePath, args)
            } else {
                guard FileManager.default.isExecutableFile(atPath: Self.screencapturePath) else {
                    return markRecordingFailed(reason: "screencapture_not_found")
                }
                handle = try FoundationRecordingProcessHandle.launch(
                    executablePath: Self.screencapturePath,
                    arguments: args
                )
            }

            let anchor = CFAbsoluteTimeGetCurrent()
            handle.onUnexpectedExit = { [weak self] exitCode in
                self?.handleUnexpectedProcessExit(exitCode: exitCode)
            }

            lock.lock()
            activeHandle = handle
            status = .recording
            recordedWithAudio = includeAudio
            recordingAnchorMonotonic = anchor
            skipOrFailureReason = nil
            lock.unlock()

            telemetry?.setVideoAnchor(anchor)
            telemetry?.logEvent("record.start", fields: [
                "output_path": recordingURL.lastPathComponent,
                "with_audio": includeAudio,
                "pid": Int(handle.processIdentifier)
            ], timestamp: anchor)
            return .recording
        } catch {
            return markRecordingFailed(reason: "launch_failed: \(error.localizedDescription)")
        }
    }

    private func evaluateSkipReason() -> String? {
        if let override = recordingEnabledOverride {
            if !override { return "disabled_by_override" }
        } else if !config.autoRecord {
            return "disabled_by_config"
        }

        if Self.isRunningUnderTests() && !allowInTestEnvironment && processLauncher == nil {
            return "test_environment"
        }
        if headlessCheck() {
            return "headless_environment"
        }
        if !screenPermissionCheck() {
            return "missing_screen_recording_permission"
        }
        return nil
    }

    private func markRecordingFailed(reason: String) -> RecordingStatus {
        lock.lock()
        status = .failed
        skipOrFailureReason = reason
        activeHandle = nil
        lock.unlock()
        telemetry?.logEvent("record.error", fields: ["error": reason])
        return .failed
    }

    private func handleUnexpectedProcessExit(exitCode: Int32) {
        lock.lock()
        guard status == .recording else {
            lock.unlock()
            return
        }
        let reason = "screencapture_exited_unexpectedly(status=\(exitCode))"
        status = .failed
        skipOrFailureReason = reason
        activeHandle = nil
        lock.unlock()
        telemetry?.logEvent("record.error", fields: ["error": reason, "exit_status": Int(exitCode)])
    }

    @discardableResult
    public func stopRecording() -> RecordingStopResult {
        lock.lock()
        if let existing = lastStopResult {
            lock.unlock()
            return existing
        }
        let handle = activeHandle
        let currentStatus = status
        let currentReason = skipOrFailureReason
        let anchor = recordingAnchorMonotonic
        activeHandle = nil
        lock.unlock()

        let duration = Self.round3(max(0.0, CFAbsoluteTimeGetCurrent() - anchor))

        guard let handle else {
            let result = RecordingStopResult(
                status: currentStatus == .idle ? .skipped : currentStatus,
                outputPath: nil,
                durationSec: duration,
                fileSizeBytes: 0,
                exitStatus: nil,
                moovValid: false,
                graceful: true,
                reason: currentReason ?? (currentStatus == .idle ? "not_started" : nil)
            )
            lock.lock()
            lastStopResult = result
            lock.unlock()
            return result
        }

        // Send SIGINT so macOS screencapture flushes frames and writes a valid QuickTime moov atom.
        var graceful = true
        if handle.isRunning {
            handle.sendInterrupt()
            if !handle.waitUntilExit(timeout: gracefulStopTimeout) {
                graceful = false
                handle.sendTerminate()
                if !handle.waitUntilExit(timeout: min(1.0, gracefulStopTimeout)) {
                    handle.sendKill()
                    _ = handle.waitUntilExit(timeout: 0.5)
                }
            }
        }

        let exitCode = handle.terminationStatus
        let rawFileSize: Int64 = {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: recordingURL.path),
                  let num = attrs[.size] as? NSNumber else { return 0 }
            return num.int64Value
        }()
        let moovValid = rawFileSize > 0 && Self.hasValidQuickTimeMoovAtom(at: recordingURL)
        let finalStatus: RecordingStatus = (rawFileSize > 0 && moovValid) ? .stopped : .failed
        let failureNote: String? = finalStatus == .failed
            ? (rawFileSize == 0 ? "empty_recording_file" : "corrupted_or_unfinalized_mov")
            : nil

        // Never leave a corrupted / unfinalized .mov file behind on disk.
        if rawFileSize > 0 && !moovValid {
            try? FileManager.default.removeItem(at: recordingURL)
        }
        let persistedSize: Int64 = moovValid ? rawFileSize : 0

        let result = RecordingStopResult(
            status: finalStatus,
            outputPath: moovValid ? recordingURL.path : nil,
            durationSec: duration,
            fileSizeBytes: persistedSize,
            exitStatus: exitCode,
            moovValid: moovValid,
            graceful: graceful,
            reason: failureNote
        )

        lock.lock()
        status = finalStatus
        if let failureNote {
            skipOrFailureReason = failureNote
        }
        lastStopResult = result
        lock.unlock()

        var logFields: [String: Any] = [
            "output_path": recordingURL.lastPathComponent,
            "duration_sec": duration,
            "file_size_bytes": Int(persistedSize),
            "exit_status": Int(exitCode),
            "moov_valid": moovValid,
            "graceful": graceful
        ]
        if let failureNote { logFields["error"] = failureNote }
        telemetry?.logEvent("record.stop", fields: logFields)
        return result
    }

    // MARK: - Step Frame Capture

    @discardableResult
    public func saveStepFrame(
        step: Int,
        phase: StepFramePhase,
        jpegData: Data,
        action: String,
        videoOffsetSec: Double? = nil,
        clickX: Int? = nil,
        clickY: Int? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil
    ) -> RecordedFrame? {
        guard !jpegData.isEmpty else { return nil }
        let fileName = String(format: "step-%03d-%@.jpg", max(1, step), phase.rawValue)
        let url = framesDir.appendingPathComponent(fileName)
        let targetDir = framesDir
        let writeBlock = {
            try? FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
            try? jpegData.write(to: url, options: .atomic)
        }
        if Self.isRunningUnderTests() {
            ioQueue.sync(execute: writeBlock)
        } else {
            ioQueue.async(execute: writeBlock)
        }

        let nowMonotonic = CFAbsoluteTimeGetCurrent()
        let offset = videoOffsetSec ?? Self.round3(max(0.0, nowMonotonic - recordingAnchorTime))
        let record = RecordedFrame(
            step: step,
            phase: phase.rawValue,
            relativePath: "frames/\(fileName)",
            timestamp: Self.round3(Date().timeIntervalSince1970),
            videoOffsetSec: offset,
            action: action,
            byteCount: jpegData.count,
            clickX: clickX,
            clickY: clickY,
            imageWidth: imageWidth,
            imageHeight: imageHeight
        )
        lock.lock()
        frames.append(record)
        lock.unlock()
        return record
    }

    // MARK: - Summary & Report Generation

    public func buildSummary(outcome: String = "completed") -> SessionSummary {
        let events = Self.readEventsJSONL(from: eventsURL)
        return buildSummary(outcome: outcome, parsedEvents: events)
    }

    public func buildSummary(outcome: String, parsedEvents: [[String: Any]]) -> SessionSummary {
        lock.lock()
        let curStatus = status
        let curReason = skipOrFailureReason
        let withAudio = recordedWithAudio
        let stopRes = lastStopResult
        let framesSnap = frames
        let startDate = createdAtDate
        let startMono = createdAtMonotonic
        lock.unlock()

        let endDate = Date()
        let durationSec = stopRes?.durationSec ?? Self.round3(max(0.0, CFAbsoluteTimeGetCurrent() - startMono))
        let fileSize: Int64 = stopRes?.fileSizeBytes ?? {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: recordingURL.path),
                  let num = attrs[.size] as? NSNumber else { return 0 }
            return num.int64Value
        }()
        let moovValid = stopRes?.moovValid ?? (fileSize > 0 && Self.hasValidQuickTimeMoovAtom(at: recordingURL))

        let sixClocks: SixClockSummary
        if let telemetry {
            sixClocks = telemetry.sixClockSummary()
        } else {
            sixClocks = Self.computeSixClocksFromEvents(parsedEvents)
        }

        // Aggregate tool calls by action name
        struct ToolBucket {
            var count = 0
            var ok = 0
            var err = 0
            var sumMs = 0.0
            var maxMs = 0.0
        }
        var toolBuckets: [String: ToolBucket] = [:]
        var errorCount = 0
        var interruptCount = 0
        var dockInterceptCount = 0

        for ev in parsedEvents {
            let name = (ev["name"] as? String) ?? ""
            if name == "action.exec" {
                let action = (ev["action"] as? String) ?? "unknown"
                let ms = (ev["ms"] as? NSNumber)?.doubleValue ?? 0.0
                let ok = (ev["ok"] as? Bool) ?? true
                var b = toolBuckets[action] ?? ToolBucket()
                b.count += 1
                if ok { b.ok += 1 } else { b.err += 1 }
                b.sumMs += ms
                b.maxMs = max(b.maxMs, ms)
                toolBuckets[action] = b
            } else if name == "error" || name == "record.error" {
                errorCount += 1
            } else if name == "turn.interrupt" {
                interruptCount += 1
            } else if name == "guard.dock_intercept" {
                dockInterceptCount += 1
            } else if name == "guard.focus_check", (ev["unexpected_switch"] as? Bool) == true {
                dockInterceptCount += 1
            }
        }

        let toolSummary = toolBuckets.keys.sorted().map { key -> ToolCallSummaryItem in
            let b = toolBuckets[key]!
            let avg = b.count > 0 ? Self.round1(b.sumMs / Double(b.count)) : 0
            return ToolCallSummaryItem(
                name: key,
                count: b.count,
                okCount: b.ok,
                errorCount: b.err,
                avgMs: avg,
                maxMs: Self.round1(b.maxMs)
            )
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]

        return SessionSummary(
            sessionId: sessionId,
            sessionDir: sessionDir.path,
            startedAt: iso.string(from: startDate),
            endedAt: iso.string(from: endDate),
            durationSec: durationSec,
            backend: backend,
            grounder: grounder,
            outcome: outcome,
            recordingStatus: curStatus,
            recordingFile: recordingURL.lastPathComponent,
            recordingWithAudio: withAudio,
            recordingFileSizeBytes: fileSize,
            recordingMoovValid: moovValid,
            recordingSkipReason: curReason,
            sixClocks: sixClocks,
            toolSummary: toolSummary,
            frames: framesSnap,
            totalEvents: parsedEvents.count,
            errorCount: errorCount,
            interruptCount: interruptCount,
            dockInterceptCount: dockInterceptCount
        )
    }

    @discardableResult
    public func writeSummaryAndReport(outcome: String = "active") -> SessionArtifacts {
        ioQueue.sync {}
        telemetry?.flush()
        let events = Self.readEventsJSONL(from: eventsURL)
        let summary = buildSummary(outcome: outcome, parsedEvents: events)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let jsonData = try? encoder.encode(summary) {
            try? jsonData.write(to: summaryURL, options: .atomic)
        }

        let html = SessionReportBuilder.renderHTML(summary: summary, events: events)
        try? Data(html.utf8).write(to: reportURL, options: .atomic)

        return SessionArtifacts(
            sessionDir: sessionDir,
            recordingURL: recordingURL,
            eventsURL: eventsURL,
            framesDir: framesDir,
            summaryURL: summaryURL,
            reportURL: reportURL
        )
    }

    @discardableResult
    public func finalize(outcome: String = "completed") -> SessionArtifacts {
        _ = stopRecording()
        let artifacts = writeSummaryAndReport(outcome: outcome)
        lock.lock()
        let alreadyFinalized = finalized
        finalized = true
        lock.unlock()
        if !alreadyFinalized {
            telemetry?.unbindSessionOutput()
        }
        return artifacts
    }

    // MARK: - JSONL Reading & Fallback 6-Clock Parsing

    public static func readEventsJSONL(from url: URL) -> [[String: Any]] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var out: [[String: Any]] = []
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(rawLine)
            if let data = line.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                out.append(obj)
            }
        }
        return out
    }

    private static func computeSixClocksFromEvents(_ events: [[String: Any]]) -> SixClockSummary {
        var turns: [TurnClockMetrics] = []
        for ev in events where (ev["name"] as? String) == "turn.end" {
            let turn = (ev["turn"] as? NSNumber)?.intValue ?? (turns.count + 1)
            let source = (ev["source"] as? String) ?? "unknown"
            let offsetsRaw = ev["clock_video_offsets"] as? [String: Any] ?? [:]
            var offsets: [String: Double] = [:]
            for (k, v) in offsetsRaw {
                if let n = v as? NSNumber { offsets[k] = n.doubleValue }
            }
            turns.append(TurnClockMetrics(
                turn: turn,
                source: source,
                startedAtVideoOffsetSec: (ev["video_offset_sec"] as? NSNumber)?.doubleValue ?? 0,
                endpointMs: (ev["endpoint_ms"] as? NSNumber)?.doubleValue,
                feedbackMs: (ev["feedback_ms"] as? NSNumber)?.doubleValue,
                pointerMs: (ev["pointer_ms"] as? NSNumber)?.doubleValue,
                actionMs: (ev["action_ms"] as? NSNumber)?.doubleValue,
                answerMs: (ev["answer_ms"] as? NSNumber)?.doubleValue,
                doneMs: (ev["done_ms"] as? NSNumber)?.doubleValue,
                clockVideoOffsets: offsets,
                framesToModel: (ev["frames_to_model"] as? NSNumber)?.intValue ?? 0,
                toolCallsCount: (ev["tool_calls_count"] as? NSNumber)?.intValue ?? 0,
                status: (ev["status"] as? String) ?? "completed",
                interrupted: (ev["interrupted"] as? Bool) ?? false,
                error: ev["error"] as? String
            ))
        }
        return SixClockSummary.compute(from: turns)
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}
