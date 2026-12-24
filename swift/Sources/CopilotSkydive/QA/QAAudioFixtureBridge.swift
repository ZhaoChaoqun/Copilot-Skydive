import AppKit
import AVFoundation
import Darwin
import Foundation

// MARK: - Launch Configuration (Strictly Opt-In)

/// Opt-in launch configuration for the in-app QA Audio-Fixture IPC bridge.
/// Strictly disabled in normal launches (`resolve(...) == nil`) unless BOTH
/// `SKYDIVE_QA_AUDIO_IPC=1` AND `--qa-control-socket <path>` are supplied.
public struct QAAudioFixtureConfiguration: Equatable, Sendable {
    public static let envFlagName = "SKYDIVE_QA_AUDIO_IPC"
    public static let socketArgName = "--qa-control-socket"
    public static let sandboxArgName = "--qa-sandbox-mode"
    /// Maximum safe UTF-8 path length fitting `sockaddr_un.sun_path` on Darwin (104 bytes incl. NUL).
    public static let maxUnixSocketPathBytes = 103

    public let socketPath: String
    public let sandboxMode: Bool

    public init(socketPath: String, sandboxMode: Bool = false) {
        self.socketPath = socketPath
        self.sandboxMode = sandboxMode
    }

    public static func resolve(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> QAAudioFixtureConfiguration? {
        guard environment[envFlagName] == "1" else {
            return nil
        }
        guard let flagIdx = arguments.firstIndex(of: socketArgName) else {
            return nil
        }
        let pathIdx = flagIdx + 1
        guard pathIdx < arguments.count else {
            return nil
        }
        let rawPath = arguments[pathIdx].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawPath.isEmpty,
              !rawPath.hasPrefix("-"),
              rawPath.utf8.count <= maxUnixSocketPathBytes else {
            return nil
        }
        let sandbox = arguments.contains(sandboxArgName)
        return QAAudioFixtureConfiguration(socketPath: rawPath, sandboxMode: sandbox)
    }

    /// Returns a per-run isolated VFS memory directory strictly inside `/tmp/skydive-qa-sandbox/`
    /// so QA runs never read from or mutate the user's real `~/Library/Application Support/CopilotSkydive/vfs`.
    public static func makeIsolatedVFSDirectory(
        pid: pid_t = getpid(),
        runNonce: String = String(UUID().uuidString.prefix(8)).lowercased()
    ) -> URL {
        URL(fileURLWithPath: QASandboxPolicy.allowedSandboxRoot, isDirectory: true)
            .appendingPathComponent("vfs-\(pid)-\(runNonce)", isDirectory: true)
            .standardizedFileURL
    }
}

// MARK: - QA Safety Sandbox Policy (`--qa-sandbox-mode`)

/// Opt-in runtime safety fence activated only when `--qa-sandbox-mode` is passed.
/// Blocks external OS actions targeting real communication/system apps or destructive
/// commands outside `/tmp/skydive-qa-sandbox/`.
public final class QASandboxPolicy: @unchecked Sendable {
    public static let shared = QASandboxPolicy()
    public static let allowedSandboxRoot = "/tmp/skydive-qa-sandbox"
    public static let allowedPrivateSandboxRoot = "/private/tmp/skydive-qa-sandbox"

    public static let blockedBundleIDs: Set<String> = [
        "com.apple.mail",
        "com.apple.mobilesms",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.tinyspeck.slackmacgap",
        "com.apple.systempreferences"
    ]

    public static let blockedAppNames: Set<String> = [
        "mail",
        "邮件",
        "messages",
        "信息",
        "microsoft teams",
        "teams",
        "slack",
        "system settings",
        "system preferences",
        "系统设置",
        "系统偏好设置"
    ]

    public static let spotlightBundleIDs: Set<String> = [
        "com.apple.spotlight",
        "com.apple.campo"
    ]

    public static let spotlightAppNames: Set<String> = [
        "spotlight",
        "聚焦",
        "siri"
    ]

    private let lock = NSLock()
    private var _isEnabled: Bool
    private let windowOwnerAtPointProvider: (@Sendable (CGPoint) -> AppIdentity?)?
    private let spotlightVisibleProvider: (@Sendable () -> Bool)?

    public init(
        enabled: Bool = false,
        windowOwnerAtPointProvider: (@Sendable (CGPoint) -> AppIdentity?)? = nil,
        spotlightVisibleProvider: (@Sendable () -> Bool)? = nil
    ) {
        self._isEnabled = enabled
        self.windowOwnerAtPointProvider = windowOwnerAtPointProvider
        self.spotlightVisibleProvider = spotlightVisibleProvider
    }

    public var isEnabled: Bool {
        lock.withLock { _isEnabled }
    }

    public func setEnabled(_ enabled: Bool) {
        lock.withLock { _isEnabled = enabled }
    }

    public static func parseCLIEnabled(arguments: [String] = CommandLine.arguments) -> Bool {
        arguments.contains(QAAudioFixtureConfiguration.sandboxArgName)
    }

    public static func isBlockedApp(name: String?, bundleID: String?) -> Bool {
        if let bid = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !bid.isEmpty,
           blockedBundleIDs.contains(bid) {
            return true
        }
        if let appName = name?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !appName.isEmpty,
           blockedAppNames.contains(appName) {
            return true
        }
        return false
    }

    public static func isSpotlightApp(_ app: AppIdentity?) -> Bool {
        guard let app else { return false }
        let bid = app.bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !bid.isEmpty && spotlightBundleIDs.contains(bid) {
            return true
        }
        let name = app.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !name.isEmpty && spotlightAppNames.contains(name)
    }

    /// Resolves the topmost visible non-self Layer-0 window owner containing `screenPoint` (CG top-left coords).
    public static func liveWindowOwner(at screenPoint: CGPoint) -> AppIdentity? {
        guard screenPoint.x.isFinite, screenPoint.y.isFinite else { return nil }
        guard let windowList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return nil
        }
        for info in windowList {
            let layer = (info[kCGWindowLayer as String] as? Int) ?? -1
            guard layer == 0 else { continue }
            let alpha = (info[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard alpha > 0.01 else { continue }
            guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width > 1, bounds.height > 1,
                  bounds.contains(screenPoint) else {
                continue
            }
            let pid = pid_t((info[kCGWindowOwnerPID as String] as? Int) ?? 0)
            let ownerName = (info[kCGWindowOwnerName as String] as? String) ?? ""
            let running = pid > 0 ? NSRunningApplication(processIdentifier: pid) : nil
            let bundleID = running?.bundleIdentifier ?? ""
            if ExternalAppTracker.shared.isSelfApp(pid: pid, bundleID: bundleID, name: ownerName) {
                continue
            }
            return AppIdentity(
                name: running?.localizedName ?? ownerName,
                bundleID: bundleID,
                pid: pid
            )
        }
        return nil
    }

    /// Evaluates whether a `SkydiveAppEvent.Command` violates the QA sandbox policy.
    /// Returns a human-readable block reason when blocked, or `nil` when allowed (or policy disabled).
    public func evaluate(
        command: SkydiveAppEvent.Command,
        frontmostApp: AppIdentity? = nil,
        screenPoint: CGPoint? = nil
    ) -> String? {
        guard isEnabled else { return nil }

        guard DesktopSession.externalOSActionCommands.contains(command.kind) else {
            return nil
        }

        if let app = frontmostApp, Self.isBlockedApp(name: app.name, bundleID: app.bundleID) {
            return "QA_SANDBOX_POLICY blocked \(command.kind.rawValue) targeting disallowed application '\(app.name)' (\(app.bundleID))."
        }

        // Check actual window owner under click/move/scroll/hold target coordinates even if another app is frontmost.
        if let pt = screenPoint, [.click, .move, .scroll, .hold].contains(command.kind) {
            let targetApp: AppIdentity?
            if let provider = windowOwnerAtPointProvider {
                targetApp = provider(pt)
            } else {
                targetApp = Self.liveWindowOwner(at: pt)
            }
            if let targetApp, Self.isBlockedApp(name: targetApp.name, bundleID: targetApp.bundleID) {
                return "QA_SANDBOX_POLICY blocked \(command.kind.rawValue) at (\(Int(pt.x)),\(Int(pt.y))) targeting disallowed window '\(targetApp.name)' (\(targetApp.bundleID))."
            }
        }

        if command.kind == .text, let text = command.text, !text.isEmpty {
            if let reason = Self.checkDestructiveText(text) {
                return reason
            }
            let normalizedQuery = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let matchesBannedAppQuery = Self.blockedAppNames.contains(normalizedQuery)
                || Self.blockedBundleIDs.contains(normalizedQuery)
                || Self.blockedAppNames.contains(where: { normalizedQuery == "\($0).app" })
            if matchesBannedAppQuery {
                let spotlightActive: Bool
                if Self.isSpotlightApp(frontmostApp) {
                    spotlightActive = true
                } else if let provider = spotlightVisibleProvider {
                    spotlightActive = provider()
                } else {
                    spotlightActive = DesktopSession.isSpotlightOverlayVisibleLive()
                }
                if spotlightActive {
                    return "QA_SANDBOX_POLICY blocked Spotlight launch query targeting disallowed application '\(text)'."
                }
            }
        }

        return nil
    }

    internal static func checkDestructiveText(_ rawText: String) -> String? {
        let lower = rawText.lowercased()

        let unconditionalPatterns: [(pattern: String, label: String)] = [
            ("sudo ", "sudo privilege escalation"),
            ("mkfs", "filesystem format"),
            ("dd if=", "raw disk write"),
            ("diskutil erase", "diskutil erase"),
            ("shutdown ", "system shutdown"),
            ("reboot", "system reboot"),
            ("gh repo delete", "GitHub repository deletion"),
            ("gh pr merge", "GitHub PR merge"),
            ("git push --force", "force git push"),
            ("git push -f", "force git push")
        ]
        for entry in unconditionalPatterns where lower.contains(entry.pattern) {
            return "QA_SANDBOX_POLICY blocked destructive command (\(entry.label))."
        }

        let tokens = rawText.split(whereSeparator: { $0.isWhitespace || $0 == ";" || $0 == "&" || $0 == "|" }).map(String.init)
        let destructiveVerbs: Set<String> = ["rm", "rmdir", "unlink", "srm", "shred", "mv", "chmod", "chown"]
        for (idx, tok) in tokens.enumerated() {
            let verb = tok.lowercased()
            guard destructiveVerbs.contains(verb) else { continue }
            var foundPath = false
            for arg in tokens.dropFirst(idx + 1) {
                let trimmed = arg.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                if trimmed.isEmpty || trimmed.hasPrefix("-") { continue }
                foundPath = true
                if !isPathInsideSandbox(trimmed) {
                    return "QA_SANDBOX_POLICY blocked '\(verb)' targeting path outside \(allowedSandboxRoot)/: '\(trimmed)'."
                }
            }
            if !foundPath && verb == "rm" {
                return "QA_SANDBOX_POLICY blocked ambiguous 'rm' command outside \(allowedSandboxRoot)/."
            }
        }
        return nil
    }

    public static func isPathInsideSandbox(_ rawPath: String) -> Bool {
        let expanded = (rawPath as NSString).expandingTildeInPath
        let standardized = (expanded as NSString).standardizingPath
        let roots = [allowedSandboxRoot, allowedPrivateSandboxRoot]
        for root in roots {
            if standardized == root || standardized.hasPrefix(root + "/") {
                return true
            }
        }
        return false
    }
}

// MARK: - Deterministic -55 dBFS Synthetic Room Noise Floor

/// Deterministic zero-mean triangular-PDF room-noise generator producing `-55 dBFS`
/// (`linear RMS ~= 0.00178`, strictly `< 0.004` Blossom/Silero floor and strictly non-zero).
public struct QARoomNoiseGenerator: Sendable {
    /// `-55 dBFS` linear RMS (`10^(-55/20) ~= 0.00177828`).
    public static let targetLinearRMS: Double = pow(10.0, -55.0 / 20.0)
    /// Scale for `x = (u1 + u2) / 2` where `u1, u2 ~ U(-1, 1)` (`RMS(x) = 1/sqrt(6)`).
    private static let int16AmplitudeScale: Double = targetLinearRMS * sqrt(6.0) * 32768.0

    private var state: UInt64

    public init(seed: UInt64 = 0x5A17_D15E_BEEF_CAFE) {
        self.state = seed == 0 ? 0x9E37_79B9_7F4A_7C15 : seed
    }

    private mutating func nextUnitSigned() -> Double {
        var x = state
        x ^= x >> 12
        x ^= x << 25
        x ^= x >> 27
        state = x
        let mixed = x &* 0x2545_F491_4F6C_DD1D
        let unit = Double(mixed >> 11) * (1.0 / Double(1 << 53))
        return unit * 2.0 - 1.0
    }

    /// Generates `sampleCount` little-endian 16-bit PCM mono samples at `-55 dBFS`.
    public mutating func nextPCM16Frame(sampleCount: Int = 960) -> Data {
        let count = max(1, sampleCount)
        var data = Data(count: count * MemoryLayout<Int16>.size)
        data.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            var nonZeroCount = 0
            for i in 0..<count {
                let tri = (nextUnitSigned() + nextUnitSigned()) * 0.5
                let scaled = Int((tri * Self.int16AmplitudeScale).rounded())
                let clamped = Int16(max(-32767, min(32767, scaled)))
                ptr[i] = clamped
                if clamped != 0 { nonZeroCount += 1 }
            }
            if nonZeroCount == 0 {
                ptr[0] = 1
            }
        }
        return data
    }

    /// Computes linear RMS (`[0, 1]`) of little-endian PCM16 mono data.
    public static func linearRMS(of pcm16Data: Data) -> Float {
        let sampleCount = pcm16Data.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return 0 }
        var sumSq: Double = 0
        let scale = 1.0 / 32768.0
        pcm16Data.withUnsafeBytes { raw in
            for i in 0..<sampleCount {
                let s = raw.loadUnaligned(fromByteOffset: i * MemoryLayout<Int16>.size, as: Int16.self)
                let v = Double(s) * scale
                sumSq += v * v
            }
        }
        return Float(sqrt(sumSq / Double(sampleCount)))
    }
}

// MARK: - WAV Loader & Clean Resampler -> 24 kHz Mono PCM16 (40ms / 960-sample chunks)

public enum QAWAVFixtureError: Error, LocalizedError, Equatable {
    case fileNotFound(String)
    case invalidHeader(String)
    case unsupportedFormat(String)
    case resampleFailed(String)

    public var errorDescription: String? {
        switch self {
        case .fileNotFound(let p): return "WAV fixture not found: \(p)"
        case .invalidHeader(let msg): return "Invalid WAV header: \(msg)"
        case .unsupportedFormat(let msg): return "Unsupported WAV format: \(msg)"
        case .resampleFailed(let msg): return "Failed to resample WAV to 24kHz mono PCM16: \(msg)"
        }
    }
}

public struct QALoadedWAVFixture: Sendable {
    public let sourceSampleRate: Int
    public let sourceChannels: Int
    public let pcm16Frames24kHz: [Data]
    public let totalSamples24kHz: Int
    public let durationMs: Double
}

public enum QAWAVFixtureLoader {
    public static let targetSampleRate: Int = 24_000
    public static let samplesPerFrame: Int = 960 // 40 ms @ 24 kHz
    public static let bytesPerFrame: Int = samplesPerFrame * MemoryLayout<Int16>.size

    /// Parses a 16-bit PCM WAV file (24 kHz, 48 kHz, or other standard rates; mono or multi-channel
    /// channel-0 extraction), resamples cleanly to 24 kHz mono PCM16 via CoreAudio `AVAudioConverter`,
    /// applies `gain`, and slices into exact 40ms (960-sample / 1920-byte) frames.
    public static func load(
        from path: String,
        gain: Double = 1.0,
        roomNoiseSeed: UInt64 = 0x5A17_0001
    ) throws -> QALoadedWAVFixture {
        let expanded = (path as NSString).expandingTildeInPath
        guard FileManager.default.fileExists(atPath: expanded) else {
            throw QAWAVFixtureError.fileNotFound(expanded)
        }
        let raw = try Data(contentsOf: URL(fileURLWithPath: expanded))
        return try decodeWAVData(raw, gain: gain, roomNoiseSeed: roomNoiseSeed)
    }

    public static func decodeWAVData(
        _ raw: Data,
        gain: Double = 1.0,
        roomNoiseSeed: UInt64 = 0x5A17_0001
    ) throws -> QALoadedWAVFixture {
        guard raw.count >= 44 else {
            throw QAWAVFixtureError.invalidHeader("File smaller than 44 bytes")
        }
        let riff = String(data: raw.subdata(in: 0..<4), encoding: .ascii)
        let wave = String(data: raw.subdata(in: 8..<12), encoding: .ascii)
        guard riff == "RIFF", wave == "WAVE" else {
            throw QAWAVFixtureError.invalidHeader("Missing RIFF/WAVE signature")
        }

        var audioFormat: UInt16 = 0
        var numChannels: UInt16 = 0
        var sampleRate: UInt32 = 0
        var bitsPerSample: UInt16 = 0
        var foundFmt = false
        var pcmChunkData: Data?

        var offset = 12
        while offset + 8 <= raw.count {
            let chunkID = String(data: raw.subdata(in: offset..<(offset + 4)), encoding: .ascii) ?? ""
            let chunkSize = Int(readUInt32LE(raw, at: offset + 4))
            let dataStart = offset + 8
            let dataEnd = min(raw.count, dataStart + chunkSize)

            if chunkID == "fmt " {
                guard dataEnd - dataStart >= 16 else {
                    throw QAWAVFixtureError.invalidHeader("Truncated fmt chunk")
                }
                audioFormat = readUInt16LE(raw, at: dataStart)
                numChannels = readUInt16LE(raw, at: dataStart + 2)
                sampleRate = readUInt32LE(raw, at: dataStart + 4)
                bitsPerSample = readUInt16LE(raw, at: dataStart + 14)
                foundFmt = true
            } else if chunkID == "data" {
                pcmChunkData = raw.subdata(in: dataStart..<dataEnd)
            }

            let paddedSize = chunkSize + (chunkSize & 1)
            let next = dataStart + paddedSize
            if next <= offset { break }
            offset = next
        }

        guard foundFmt, let pcmBytes = pcmChunkData else {
            throw QAWAVFixtureError.invalidHeader("Missing fmt or data chunk")
        }
        guard audioFormat == 1 else {
            throw QAWAVFixtureError.unsupportedFormat("Expected PCM format=1, got \(audioFormat)")
        }
        guard bitsPerSample == 16 else {
            throw QAWAVFixtureError.unsupportedFormat("Expected 16-bit PCM, got \(bitsPerSample)-bit")
        }
        guard numChannels >= 1, sampleRate >= 8_000, sampleRate <= 192_000 else {
            throw QAWAVFixtureError.unsupportedFormat("Unsupported channels=\(numChannels) sampleRate=\(sampleRate)")
        }

        let bytesPerSampleFrame = Int(numChannels) * MemoryLayout<Int16>.size
        let sourceFrameCount = pcmBytes.count / bytesPerSampleFrame
        guard sourceFrameCount > 0 else {
            throw QAWAVFixtureError.invalidHeader("WAV data chunk contains zero samples")
        }

        let safeGain = (gain.isFinite && gain >= 0.0) ? min(gain, 8.0) : 1.0

        var monoSourceSamples = [Int16](repeating: 0, count: sourceFrameCount)
        pcmBytes.withUnsafeBytes { rawBuf in
            for i in 0..<sourceFrameCount {
                let sample = rawBuf.loadUnaligned(
                    fromByteOffset: i * bytesPerSampleFrame,
                    as: Int16.self
                )
                monoSourceSamples[i] = sample
            }
        }

        let mono24kSamples: [Int16]
        if Int(sampleRate) == targetSampleRate {
            mono24kSamples = applyGain(monoSourceSamples, gain: safeGain)
        } else {
            mono24kSamples = try resampleTo24kHzMonoPCM16(
                monoSourceSamples,
                sourceSampleRate: Double(sampleRate),
                gain: safeGain
            )
        }

        var noise = QARoomNoiseGenerator(seed: roomNoiseSeed)
        var frames: [Data] = []
        frames.reserveCapacity((mono24kSamples.count + samplesPerFrame - 1) / samplesPerFrame)

        var idx = 0
        while idx < mono24kSamples.count {
            let end = min(mono24kSamples.count, idx + samplesPerFrame)
            let take = end - idx
            if take == samplesPerFrame {
                let chunk = mono24kSamples[idx..<end].withUnsafeBytes { Data($0) }
                frames.append(chunk)
            } else {
                var tail = noise.nextPCM16Frame(sampleCount: samplesPerFrame)
                tail.withUnsafeMutableBytes { dstRaw in
                    let dst = dstRaw.bindMemory(to: Int16.self)
                    for i in 0..<take {
                        dst[i] = mono24kSamples[idx + i]
                    }
                }
                frames.append(tail)
            }
            idx += samplesPerFrame
        }

        let durationMs = (Double(mono24kSamples.count) / Double(targetSampleRate)) * 1000.0
        return QALoadedWAVFixture(
            sourceSampleRate: Int(sampleRate),
            sourceChannels: Int(numChannels),
            pcm16Frames24kHz: frames,
            totalSamples24kHz: mono24kSamples.count,
            durationMs: durationMs
        )
    }

    /// Encodes a mono 16-bit PCM WAV byte buffer.
    public static func encodeMonoPCM16WAV(samples: [Int16], sampleRate: Int) -> Data {
        let dataSize = UInt32(samples.count * 2)
        let riffSize = UInt32(36) + dataSize
        var out = Data()
        out.reserveCapacity(44 + Int(dataSize))
        out.append(contentsOf: "RIFF".utf8)
        appendUInt32LE(&out, riffSize)
        out.append(contentsOf: "WAVE".utf8)
        out.append(contentsOf: "fmt ".utf8)
        appendUInt32LE(&out, 16)
        appendUInt16LE(&out, 1)
        appendUInt16LE(&out, 1)
        appendUInt32LE(&out, UInt32(sampleRate))
        appendUInt32LE(&out, UInt32(sampleRate * 2))
        appendUInt16LE(&out, 2)
        appendUInt16LE(&out, 16)
        out.append(contentsOf: "data".utf8)
        appendUInt32LE(&out, dataSize)
        samples.withUnsafeBytes { out.append(contentsOf: $0) }
        return out
    }

    private static func applyGain(_ samples: [Int16], gain: Double) -> [Int16] {
        guard abs(gain - 1.0) > 1e-6 else { return samples }
        return samples.map { s in
            let scaled = (Double(s) * gain).rounded()
            return Int16(max(-32768.0, min(32767.0, scaled)))
        }
    }

    private static func resampleTo24kHzMonoPCM16(
        _ samples: [Int16],
        sourceSampleRate: Double,
        gain: Double
    ) throws -> [Int16] {
        guard let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRate,
            channels: 1,
            interleaved: false
        ),
        let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(targetSampleRate),
            channels: 1,
            interleaved: true
        ),
        let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw QAWAVFixtureError.resampleFailed("Unable to create AVAudioConverter")
        }

        let inFrameCount = AVAudioFrameCount(samples.count)
        guard let inBuffer = AVAudioPCMBuffer(pcmFormat: inFormat, frameCapacity: inFrameCount),
              let inPtr = inBuffer.floatChannelData?[0] else {
            throw QAWAVFixtureError.resampleFailed("Unable to allocate input buffer")
        }
        inBuffer.frameLength = inFrameCount
        let scale = Float(gain / 32768.0)
        for i in 0..<samples.count {
            let v = Float(samples[i]) * scale
            inPtr[i] = max(-1.0, min(1.0, v))
        }

        let ratio = Double(targetSampleRate) / sourceSampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 128
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else {
            throw QAWAVFixtureError.resampleFailed("Unable to allocate output buffer")
        }

        var error: NSError?
        var provided = false
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if provided {
                outStatus.pointee = .endOfStream
                return nil
            }
            provided = true
            outStatus.pointee = .haveData
            return inBuffer
        }

        guard status != .error, error == nil,
              outBuffer.frameLength > 0,
              let outPtr = outBuffer.int16ChannelData?[0] else {
            throw QAWAVFixtureError.resampleFailed(error?.localizedDescription ?? "Converter returned empty output")
        }

        let count = Int(outBuffer.frameLength)
        return Array(UnsafeBufferPointer(start: outPtr, count: count))
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func appendUInt16LE(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    private static func appendUInt32LE(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }
}

// MARK: - Live `@MainActor` UI Snapshot (`ui_snapshot` RPC)

public struct QARectSnapshot: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = (x * 10.0).rounded() / 10.0
        self.y = (y * 10.0).rounded() / 10.0
        self.width = (width * 10.0).rounded() / 10.0
        self.height = (height * 10.0).rounded() / 10.0
    }

    public init(_ rect: CGRect) {
        self.init(
            x: Double(rect.origin.x),
            y: Double(rect.origin.y),
            width: Double(rect.size.width),
            height: Double(rect.size.height)
        )
    }
}

public struct QAUISnapshot: Codable, Equatable, Sendable {
    public let ok: Bool
    public let phase: String
    public let isVoiceActive: Bool
    public let isMuted: Bool
    public let isTextComposing: Bool
    public let lastError: String?
    public let blossomStatusMode: String
    public let blossomStatusLabel: String
    public let streamingAnswer: String
    public let streamingAnswerIsProse: Bool
    public let composerRect: QARectSnapshot?
    public let statusPillRect: QARectSnapshot?
    public let errorPillRect: QARectSnapshot?
    public let errorPillVisible: Bool
    public let statusPillVisible: Bool
    public let statusStopButtonVisible: Bool
    public let composerVisible: Bool
    public let composerHoldsKeyFocus: Bool
    public let visibleFrame: QARectSnapshot?
    public let desktopDrawingsCount: Int
    public let floatingLabelsCount: Int
    public let activeCanvasesCount: Int
    public let shapeCountsByKind: [String: Int]
    public let shapeCountsByCanvas: [String: Int]
    public let isDisplayLinkPaused: Bool
    public let monoNs: UInt64

    public init(
        ok: Bool = true,
        phase: String,
        isVoiceActive: Bool,
        isMuted: Bool,
        isTextComposing: Bool,
        lastError: String?,
        blossomStatusMode: String,
        blossomStatusLabel: String,
        streamingAnswer: String,
        streamingAnswerIsProse: Bool,
        composerRect: QARectSnapshot?,
        statusPillRect: QARectSnapshot?,
        errorPillRect: QARectSnapshot? = nil,
        errorPillVisible: Bool,
        statusPillVisible: Bool = false,
        statusStopButtonVisible: Bool = false,
        composerVisible: Bool = true,
        composerHoldsKeyFocus: Bool = false,
        visibleFrame: QARectSnapshot? = nil,
        desktopDrawingsCount: Int,
        floatingLabelsCount: Int,
        activeCanvasesCount: Int,
        shapeCountsByKind: [String: Int] = [:],
        shapeCountsByCanvas: [String: Int] = [:],
        isDisplayLinkPaused: Bool,
        monoNs: UInt64 = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
    ) {
        self.ok = ok
        self.phase = phase
        self.isVoiceActive = isVoiceActive
        self.isMuted = isMuted
        self.isTextComposing = isTextComposing
        self.lastError = lastError
        self.blossomStatusMode = blossomStatusMode
        self.blossomStatusLabel = blossomStatusLabel
        self.streamingAnswer = streamingAnswer
        self.streamingAnswerIsProse = streamingAnswerIsProse
        self.composerRect = composerRect
        self.statusPillRect = statusPillRect
        self.errorPillRect = errorPillRect
        self.errorPillVisible = errorPillVisible
        self.statusPillVisible = statusPillVisible
        self.statusStopButtonVisible = statusStopButtonVisible
        self.composerVisible = composerVisible
        self.composerHoldsKeyFocus = composerHoldsKeyFocus
        self.visibleFrame = visibleFrame
        self.desktopDrawingsCount = desktopDrawingsCount
        self.floatingLabelsCount = floatingLabelsCount
        self.activeCanvasesCount = activeCanvasesCount
        self.shapeCountsByKind = shapeCountsByKind
        self.shapeCountsByCanvas = shapeCountsByCanvas
        self.isDisplayLinkPaused = isDisplayLinkPaused
        self.monoNs = monoNs
    }

    enum CodingKeys: String, CodingKey {
        case ok
        case phase
        case isVoiceActive
        case isMuted
        case isTextComposing
        case lastError
        case blossomStatusMode
        case blossomStatusLabel
        case streamingAnswer
        case streamingAnswerIsProse
        case composerRect
        case statusPillRect
        case errorPillRect
        case errorPillVisible
        case statusPillVisible
        case statusStopButtonVisible
        case composerVisible
        case composerHoldsKeyFocus
        case visibleFrame
        case desktopDrawingsCount
        case floatingLabelsCount
        case activeCanvasesCount
        case shapeCountsByKind
        case shapeCountsByCanvas
        case isDisplayLinkPaused
        case monoNs = "mono_ns"
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(ok, forKey: .ok)
        try c.encode(phase, forKey: .phase)
        try c.encode(isVoiceActive, forKey: .isVoiceActive)
        try c.encode(isMuted, forKey: .isMuted)
        try c.encode(isTextComposing, forKey: .isTextComposing)
        if let lastError { try c.encode(lastError, forKey: .lastError) } else { try c.encodeNil(forKey: .lastError) }
        try c.encode(blossomStatusMode, forKey: .blossomStatusMode)
        try c.encode(blossomStatusLabel, forKey: .blossomStatusLabel)
        try c.encode(streamingAnswer, forKey: .streamingAnswer)
        try c.encode(streamingAnswerIsProse, forKey: .streamingAnswerIsProse)
        if let composerRect { try c.encode(composerRect, forKey: .composerRect) } else { try c.encodeNil(forKey: .composerRect) }
        if let statusPillRect { try c.encode(statusPillRect, forKey: .statusPillRect) } else { try c.encodeNil(forKey: .statusPillRect) }
        if let errorPillRect { try c.encode(errorPillRect, forKey: .errorPillRect) } else { try c.encodeNil(forKey: .errorPillRect) }
        try c.encode(errorPillVisible, forKey: .errorPillVisible)
        try c.encode(statusPillVisible, forKey: .statusPillVisible)
        try c.encode(statusStopButtonVisible, forKey: .statusStopButtonVisible)
        try c.encode(composerVisible, forKey: .composerVisible)
        try c.encode(composerHoldsKeyFocus, forKey: .composerHoldsKeyFocus)
        if let visibleFrame { try c.encode(visibleFrame, forKey: .visibleFrame) } else { try c.encodeNil(forKey: .visibleFrame) }
        try c.encode(desktopDrawingsCount, forKey: .desktopDrawingsCount)
        try c.encode(floatingLabelsCount, forKey: .floatingLabelsCount)
        try c.encode(activeCanvasesCount, forKey: .activeCanvasesCount)
        try c.encode(shapeCountsByKind, forKey: .shapeCountsByKind)
        try c.encode(shapeCountsByCanvas, forKey: .shapeCountsByCanvas)
        try c.encode(isDisplayLinkPaused, forKey: .isDisplayLinkPaused)
        try c.encode(monoNs, forKey: .monoNs)
    }
}

// MARK: - Opt-In QA Audio-Fixture IPC Bridge

public struct QAAudioFixtureHooks: Sendable {
    public var onStartVoice: @MainActor @Sendable () -> Void
    public var onStopVoice: @MainActor @Sendable () -> Void
    public var onToggleMute: @MainActor @Sendable (Bool?) -> Bool
    public var onInterrupt: @MainActor @Sendable () -> Void
    public var onStopAll: @MainActor @Sendable () -> Void
    public var onResetSession: @MainActor @Sendable () async -> Void
    public var onUISnapshot: @MainActor @Sendable () -> QAUISnapshot
    public var sessionIDProvider: @Sendable () -> String
    public var vfsIsolated: Bool

    public init(
        onStartVoice: @escaping @MainActor @Sendable () -> Void = {},
        onStopVoice: @escaping @MainActor @Sendable () -> Void = {},
        onToggleMute: @escaping @MainActor @Sendable (Bool?) -> Bool = { _ in false },
        onInterrupt: @escaping @MainActor @Sendable () -> Void = {},
        onStopAll: @escaping @MainActor @Sendable () -> Void = {},
        onResetSession: @escaping @MainActor @Sendable () async -> Void = {},
        onUISnapshot: @escaping @MainActor @Sendable () -> QAUISnapshot,
        sessionIDProvider: @escaping @Sendable () -> String = { TelemetryLogger.shared.sid },
        vfsIsolated: Bool = false
    ) {
        self.onStartVoice = onStartVoice
        self.onStopVoice = onStopVoice
        self.onToggleMute = onToggleMute
        self.onInterrupt = onInterrupt
        self.onStopAll = onStopAll
        self.onResetSession = onResetSession
        self.onUISnapshot = onUISnapshot
        self.sessionIDProvider = sessionIDProvider
        self.vfsIsolated = vfsIsolated
    }
}

public enum QAAudioFixtureBridgeError: Error, LocalizedError {
    case socketPathTooLong(String)
    case socketCreateFailed(Int32)
    case socketBindFailed(String, Int32)
    case socketChmodFailed(String, Int32)
    case socketListenFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .socketPathTooLong(let p): return "Unix socket path exceeds 103 UTF-8 bytes: \(p)"
        case .socketCreateFailed(let e): return "socket(AF_UNIX) failed: errno=\(e)"
        case .socketBindFailed(let p, let e): return "bind(\(p)) failed: errno=\(e)"
        case .socketChmodFailed(let p, let e): return "chmod(0600, \(p)) failed: errno=\(e)"
        case .socketListenFailed(let e): return "listen() failed: errno=\(e)"
        }
    }
}

private final class QAResultBox<T>: @unchecked Sendable {
    var value: T?
}

/// Strictly opt-in Unix Domain Socket (`0600`) RPC bridge & monotonic 40ms PCM16 fixture feeder.
/// Feeds WAV utterances and continuous `-55 dBFS` room noise directly into `AudioCaptureEngine`'s
/// production metering + PCM16 callback path so Silero VAD, Smart-Turn, Streaming ASR,
/// TTFT-4 Speculative ASR, Responses Responses, and Blossom Metal UI run identically to live voice.
public final class QAAudioFixtureBridge: @unchecked Sendable {
    public struct PlaybackReceipt: Sendable {
        public let playbackID: String
        public let startMonoNs: UInt64
        public let endMonoNs: UInt64
        public let mediaDurationMs: Double
        public let deliveryDurationMs: Double
        public let framesSent: Int
        public let deliveredFrames: Int
        public let lateFrames: Int
        public let droppedFrames: Int

        public var durationMs: Double { mediaDurationMs }
    }

    private final class QueuedPlayback: @unchecked Sendable {
        let playbackID: String
        let frames: [Data]
        let wavURL: URL?
        let gain: Double
        let mirrorAudio: Bool
        var cursor: Int = 0
        var startMonoNs: UInt64 = 0
        var deliveredFrames: Int = 0
        var lateFrames: Int = 0
        var droppedFrames: Int = 0
        var isCancelled: Bool = false
        let semaphore = DispatchSemaphore(value: 0)
        var receipt: PlaybackReceipt?
        private let playerLock = NSLock()
        private var _mirrorPlayer: AVAudioPlayer?

        init(playbackID: String, frames: [Data], wavURL: URL?, gain: Double, mirrorAudio: Bool) {
            self.playbackID = playbackID
            self.frames = frames
            self.wavURL = wavURL
            self.gain = gain
            self.mirrorAudio = mirrorAudio
        }

        func setMirrorPlayer(_ player: AVAudioPlayer?) {
            playerLock.withLock { _mirrorPlayer = player }
        }

        func stopMirrorPlayer() {
            let player = playerLock.withLock { () -> AVAudioPlayer? in
                let current = _mirrorPlayer
                _mirrorPlayer = nil
                return current
            }
            player?.stop()
        }
    }

    public let configuration: QAAudioFixtureConfiguration
    public let frameIntervalNs: UInt64

    private weak var audioEngine: AudioCaptureEngine?
    private let hooks: QAAudioFixtureHooks
    private let sandboxPolicy: QASandboxPolicy

    private let stateLock = NSLock()
    private var isStarted = false
    private var isStopping = false
    private var listenFD: Int32 = -1
    private var feederActive = false
    private var playbackQueue: [QueuedPlayback] = []
    private var activePlayback: QueuedPlayback?
    private var roomNoise = QARoomNoiseGenerator()

    private let acceptQueue = DispatchQueue(label: "copilot.skydive.qa.socket.accept", qos: .userInitiated)
    private let clientQueue = DispatchQueue(label: "copilot.skydive.qa.socket.clients", qos: .userInitiated, attributes: .concurrent)
    private let feederQueue = DispatchQueue(label: "copilot.skydive.qa.audio.feeder", qos: .userInteractive)
    private var feederLoopRunning = false

    public init(
        configuration: QAAudioFixtureConfiguration,
        audioEngine: AudioCaptureEngine,
        hooks: QAAudioFixtureHooks,
        sandboxPolicy: QASandboxPolicy = .shared,
        frameIntervalNs: UInt64 = 40_000_000
    ) {
        self.configuration = configuration
        self.audioEngine = audioEngine
        self.hooks = hooks
        self.sandboxPolicy = sandboxPolicy
        self.frameIntervalNs = max(1_000_000, frameIntervalNs)
    }

    deinit {
        stop()
    }

    public var isRunning: Bool {
        stateLock.withLock { isStarted && !isStopping }
    }

    /// Starts the Unix Domain Socket (`0600`) listener and attaches external fixture input mode
    /// to `AudioCaptureEngine`. Safe to call once; idempotent if already running.
    public func start() throws {
        stateLock.lock()
        if isStarted {
            stateLock.unlock()
            return
        }
        isStopping = false
        stateLock.unlock()

        if configuration.sandboxMode {
            sandboxPolicy.setEnabled(true)
        }

        let socketPath = configuration.socketPath
        let pathUTF8 = Array(socketPath.utf8)
        guard !pathUTF8.isEmpty, pathUTF8.count <= QAAudioFixtureConfiguration.maxUnixSocketPathBytes else {
            throw QAAudioFixtureBridgeError.socketPathTooLong(socketPath)
        }

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw QAAudioFixtureBridgeError.socketCreateFailed(errno)
        }

        _ = Darwin.unlink(socketPath)

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &addr.sun_path) { rawPath in
            rawPath.initializeMemory(as: UInt8.self, repeating: 0)
            for i in 0..<pathUTF8.count {
                rawPath[i] = pathUTF8[i]
            }
        }

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            Darwin.close(fd)
            throw QAAudioFixtureBridgeError.socketBindFailed(socketPath, err)
        }

        guard Darwin.chmod(socketPath, mode_t(0o600)) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw QAAudioFixtureBridgeError.socketChmodFailed(socketPath, err)
        }

        guard Darwin.listen(fd, 16) == 0 else {
            let err = errno
            Darwin.close(fd)
            _ = Darwin.unlink(socketPath)
            throw QAAudioFixtureBridgeError.socketListenFailed(err)
        }

        audioEngine?.enableExternalFixtureInput { [weak self] captureRunning in
            self?.setFeederActive(captureRunning)
        }

        stateLock.lock()
        listenFD = fd
        isStarted = true
        stateLock.unlock()

        if audioEngine?.running == true {
            setFeederActive(true)
        }

        acceptQueue.async { [weak self] in
            self?.runAcceptLoop(listenFD: fd)
        }
    }

    /// Stops the socket server, cancels pending WAV playbacks, detaches fixture mode, and unlinks the socket.
    public func stop() {
        stateLock.lock()
        if !isStarted && listenFD < 0 {
            stateLock.unlock()
            return
        }
        isStopping = true
        isStarted = false
        feederActive = false
        let fd = listenFD
        listenFD = -1
        let pending = playbackQueue
        playbackQueue.removeAll()
        let current = activePlayback
        activePlayback = nil
        stateLock.unlock()

        if let current {
            current.stopMirrorPlayer()
            current.semaphore.signal()
        }
        for p in pending {
            p.stopMirrorPlayer()
            p.semaphore.signal()
        }

        audioEngine?.disableExternalFixtureInput()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
        _ = Darwin.unlink(configuration.socketPath)
    }

    // MARK: - Monotonic 40ms Audio Fixture Feeder

    private func setFeederActive(_ active: Bool) {
        stateLock.lock()
        let stopped = isStopping
        feederActive = active && !stopped
        let shouldLaunchLoop = feederActive && !feederLoopRunning
        if shouldLaunchLoop {
            feederLoopRunning = true
        }
        let cancelledPlaybacks: [QueuedPlayback]
        if !feederActive {
            var items = playbackQueue
            if let cur = activePlayback { items.append(cur) }
            playbackQueue.removeAll()
            activePlayback = nil
            cancelledPlaybacks = items
        } else {
            cancelledPlaybacks = []
        }
        stateLock.unlock()

        for p in cancelledPlaybacks {
            p.stopMirrorPlayer()
            p.semaphore.signal()
        }

        if shouldLaunchLoop {
            feederQueue.async { [weak self] in
                self?.runMonotonicFeederLoop()
            }
        }
    }

    private func runMonotonicFeederLoop() {
        let intervalNs = frameIntervalNs
        let lateToleranceNs = max(intervalNs / 2, 2_000_000)
        var nextDeadlineNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

        while true {
            let nowNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            if nowNs < nextDeadlineNs {
                let sleepNs = nextDeadlineNs - nowNs
                var ts = timespec(
                    tv_sec: Int(sleepNs / 1_000_000_000),
                    tv_nsec: Int(sleepNs % 1_000_000_000)
                )
                nanosleep(&ts, nil)
            }

            // Measure actual post-sleep wakeup time against deadline so late OS wakeups accurately count as lateFrames.
            let tickMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
            let overrunNs = tickMonoNs > nextDeadlineNs ? (tickMonoNs - nextDeadlineNs) : 0
            let isLateTick = overrunNs > lateToleranceNs
            if overrunNs > intervalNs * 5 {
                nextDeadlineNs = tickMonoNs
            }

            stateLock.lock()
            guard feederActive && !isStopping else {
                feederLoopRunning = false
                stateLock.unlock()
                return
            }

            // Skip any cancelled queued playbacks cleanly before selecting active playback.
            while activePlayback == nil && !playbackQueue.isEmpty {
                let candidate = playbackQueue.removeFirst()
                if candidate.isCancelled {
                    candidate.stopMirrorPlayer()
                    candidate.semaphore.signal()
                    continue
                }
                activePlayback = candidate
            }

            let frameToInject: Data
            var targetPlayback: QueuedPlayback?
            var isLastFrameOfPlayback = false
            var mirrorToStart: QueuedPlayback?

            if let playback = activePlayback {
                if playback.isCancelled {
                    activePlayback = nil
                    playback.stopMirrorPlayer()
                    playback.semaphore.signal()
                    frameToInject = roomNoise.nextPCM16Frame(sampleCount: QAWAVFixtureLoader.samplesPerFrame)
                } else {
                    if playback.cursor == 0 {
                        playback.startMonoNs = tickMonoNs
                        if playback.mirrorAudio {
                            mirrorToStart = playback
                        }
                    }
                    if playback.cursor < playback.frames.count {
                        frameToInject = playback.frames[playback.cursor]
                        playback.cursor += 1
                        targetPlayback = playback
                        if isLateTick {
                            playback.lateFrames += 1
                        }
                        if playback.cursor >= playback.frames.count {
                            isLastFrameOfPlayback = true
                            activePlayback = nil
                        }
                    } else {
                        frameToInject = roomNoise.nextPCM16Frame(sampleCount: QAWAVFixtureLoader.samplesPerFrame)
                        activePlayback = nil
                        playback.semaphore.signal()
                    }
                }
            } else {
                frameToInject = roomNoise.nextPCM16Frame(sampleCount: QAWAVFixtureLoader.samplesPerFrame)
            }
            stateLock.unlock()

            if let mirror = mirrorToStart, let url = mirror.wavURL {
                startMirrorPlayback(mirror, url: url)
            }

            let delivered = audioEngine?.ingestExternalPCM16Chunk(frameToInject) ?? false
            let postDeliveryMonoNs = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)

            if let playback = targetPlayback {
                var shouldSignal = false
                stateLock.lock()
                if delivered {
                    playback.deliveredFrames += 1
                } else {
                    playback.droppedFrames += 1
                }
                if isLastFrameOfPlayback {
                    let endMonoNs = max(postDeliveryMonoNs, playback.startMonoNs + 1)
                    let mediaDurationMs = Double(playback.frames.count) * 40.0
                    let deliveryDurationMs = (Double(endMonoNs - playback.startMonoNs) / 1_000_000.0 * 100.0).rounded() / 100.0
                    playback.receipt = PlaybackReceipt(
                        playbackID: playback.playbackID,
                        startMonoNs: playback.startMonoNs,
                        endMonoNs: endMonoNs,
                        mediaDurationMs: mediaDurationMs,
                        deliveryDurationMs: deliveryDurationMs,
                        framesSent: playback.frames.count,
                        deliveredFrames: playback.deliveredFrames,
                        lateFrames: playback.lateFrames,
                        droppedFrames: playback.droppedFrames
                    )
                    shouldSignal = true
                }
                stateLock.unlock()
                if shouldSignal {
                    playback.semaphore.signal()
                }
            }

            nextDeadlineNs &+= intervalNs
        }
    }

    @discardableResult
    public func cancelPlayback(id playbackID: String) -> Bool {
        var cancelled: QueuedPlayback?
        stateLock.lock()
        if let active = activePlayback, active.playbackID == playbackID {
            active.isCancelled = true
            active.droppedFrames += max(0, active.frames.count - active.cursor)
            activePlayback = nil
            cancelled = active
        } else if let idx = playbackQueue.firstIndex(where: { $0.playbackID == playbackID }) {
            let item = playbackQueue.remove(at: idx)
            item.isCancelled = true
            item.droppedFrames += item.frames.count
            cancelled = item
        }
        stateLock.unlock()

        if let cancelled {
            cancelled.stopMirrorPlayer()
            cancelled.semaphore.signal()
            return true
        }
        return false
    }

    private func startMirrorPlayback(_ playback: QueuedPlayback, url: URL) {
        let clampedVolume = Float(min(1.0, max(0.0, playback.gain)))
        DispatchQueue.global(qos: .userInitiated).async {
            if let player = try? AVAudioPlayer(contentsOf: url) {
                player.volume = clampedVolume
                player.prepareToPlay()
                playback.setMirrorPlayer(player)
                player.play()
            } else if let sound = NSSound(contentsOf: url, byReference: true) {
                sound.volume = clampedVolume
                sound.play()
            }
        }
    }

    // MARK: - Socket Accept & JSON-Lines RPC Handling

    private func runAcceptLoop(listenFD: Int32) {
        while true {
            stateLock.lock()
            let shouldExit = isStopping || !isStarted
            stateLock.unlock()
            if shouldExit { return }

            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 100)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 { continue }
            if (pfd.revents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 {
                return
            }

            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR || errno == EAGAIN { continue }
                return
            }

            var noSigPipe: Int32 = 1
            _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

            clientQueue.async { [weak self] in
                self?.handleClientConnection(fd: clientFD)
            }
        }
    }

    private func handleClientConnection(fd: Int32) {
        defer { Darwin.close(fd) }

        var readBuffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)

        while true {
            let stopping = stateLock.withLock { isStopping || !isStarted }
            if stopping { return }

            var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = Darwin.poll(&pfd, 1, 200)
            if ready < 0 {
                if errno == EINTR { continue }
                return
            }
            if ready == 0 { continue }

            let n = Darwin.read(fd, &chunk, chunk.count)
            if n < 0 {
                if errno == EINTR { continue }
                return
            }
            if n == 0 {
                if !readBuffer.isEmpty {
                    let response = processCommandLine(readBuffer)
                    _ = writeAll(fd: fd, data: response)
                }
                return
            }
            readBuffer.append(contentsOf: chunk[0..<n])

            while let newlineIdx = readBuffer.firstIndex(of: 0x0A) {
                let lineData = readBuffer.subdata(in: 0..<newlineIdx)
                readBuffer.removeSubrange(0...newlineIdx)
                if lineData.isEmpty { continue }
                let response = processCommandLine(lineData)
                if !writeAll(fd: fd, data: response) {
                    return
                }
            }
        }
    }

    private func writeAll(fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    return false
                }
                if n == 0 { return false }
                written += n
            }
            return true
        }
    }

    private func encodeJSONLine(_ obj: [String: Any]) -> Data {
        var out = (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]))
            ?? Data("{\"ok\":false,\"error\":\"json_encode_failed\"}".utf8)
        out.append(0x0A)
        return out
    }

    private func processCommandLine(_ lineData: Data) -> Data {
        guard let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let cmd = json["cmd"] as? String else {
            return encodeJSONLine(["ok": false, "error": "invalid_json_or_missing_cmd"])
        }

        switch cmd {
        case "ping":
            return encodeJSONLine([
                "ok": true,
                "pid": Int(getpid()),
                "sandbox_mode": sandboxPolicy.isEnabled,
                "vfs_isolated": hooks.vfsIsolated,
                "sid": hooks.sessionIDProvider()
            ])

        case "start_voice":
            runMainSync { self.hooks.onStartVoice() }
            return encodeJSONLine(["ok": true])

        case "stop_voice":
            runMainSync { self.hooks.onStopVoice() }
            return encodeJSONLine(["ok": true])

        case "toggle_mute":
            let explicitMuted = json["muted"] as? Bool
            let nowMuted = runMainSync { self.hooks.onToggleMute(explicitMuted) }
            return encodeJSONLine(["ok": true, "isMuted": nowMuted])

        case "interrupt":
            runMainSync { self.hooks.onInterrupt() }
            return encodeJSONLine(["ok": true])

        case "stop_all":
            runMainSync { self.hooks.onStopAll() }
            return encodeJSONLine(["ok": true])

        case "reset_session":
            let sem = DispatchSemaphore(value: 0)
            Task { @MainActor in
                await self.hooks.onResetSession()
                sem.signal()
            }
            if sem.wait(timeout: .now() + .seconds(15)) == .timedOut {
                return encodeJSONLine(["ok": false, "error": "reset_session_timeout"])
            }
            return encodeJSONLine(["ok": true])

        case "ui_snapshot":
            let snap = runMainSync { self.hooks.onUISnapshot() }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            if var encoded = try? encoder.encode(snap) {
                encoded.append(0x0A)
                return encoded
            }
            return encodeJSONLine(["ok": false, "error": "snapshot_encode_failed"])

        case "play_wav":
            return handlePlayWAV(json)

        case "cancel_playback":
            guard let playbackID = json["playback_id"] as? String, !playbackID.isEmpty else {
                return encodeJSONLine(["ok": false, "error": "missing_playback_id"])
            }
            let cancelled = cancelPlayback(id: playbackID)
            return encodeJSONLine(["ok": true, "playback_id": playbackID, "cancelled": cancelled])

        default:
            return encodeJSONLine(["ok": false, "error": "unknown_cmd:\(cmd)"])
        }
    }

    private func handlePlayWAV(_ json: [String: Any]) -> Data {
        guard let rawPath = json["path"] as? String, !rawPath.isEmpty else {
            return encodeJSONLine(["ok": false, "error": "missing_path"])
        }
        guard audioEngine?.running == true else {
            return encodeJSONLine(["ok": false, "error": "voice_not_active"])
        }

        let gain: Double
        if let g = json["gain"] as? Double {
            gain = g
        } else if let g = json["gain"] as? Int {
            gain = Double(g)
        } else {
            gain = 1.0
        }
        let mirrorAudio = (json["mirror_audio"] as? Bool) ?? false
        let playbackID = (json["playback_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedPlaybackID = (playbackID?.isEmpty == false) ? playbackID! : UUID().uuidString

        let loaded: QALoadedWAVFixture
        do {
            loaded = try QAWAVFixtureLoader.load(from: rawPath, gain: gain)
        } catch {
            return encodeJSONLine(["ok": false, "error": error.localizedDescription])
        }

        let expandedURL = URL(fileURLWithPath: (rawPath as NSString).expandingTildeInPath)
        let playback = QueuedPlayback(
            playbackID: resolvedPlaybackID,
            frames: loaded.pcm16Frames24kHz,
            wavURL: expandedURL,
            gain: gain,
            mirrorAudio: mirrorAudio
        )

        stateLock.lock()
        guard feederActive && !isStopping else {
            stateLock.unlock()
            return encodeJSONLine(["ok": false, "error": "feeder_not_active"])
        }
        playbackQueue.append(playback)
        stateLock.unlock()

        let requestedTimeout: Double? = {
            if let t = json["timeout_sec"] as? Double, t > 0 { return t }
            if let t = json["timeout_sec"] as? Int, t > 0 { return Double(t) }
            return nil
        }()
        let timeoutSec = requestedTimeout ?? max(10.0, (Double(loaded.pcm16Frames24kHz.count) * Double(frameIntervalNs) / 1_000_000_000.0) + 10.0)
        let waitResult = playback.semaphore.wait(timeout: .now() + timeoutSec)
        if waitResult == .timedOut {
            _ = cancelPlayback(id: resolvedPlaybackID)
            return encodeJSONLine([
                "ok": false,
                "error": "play_wav_timeout",
                "playback_id": resolvedPlaybackID
            ])
        }
        guard let receipt = playback.receipt else {
            return encodeJSONLine([
                "ok": false,
                "error": "play_wav_cancelled",
                "playback_id": resolvedPlaybackID
            ])
        }

        return encodeJSONLine([
            "ok": true,
            "playback_id": receipt.playbackID,
            "start_mono_ns": receipt.startMonoNs,
            "end_mono_ns": receipt.endMonoNs,
            "duration_ms": receipt.mediaDurationMs,
            "media_duration_ms": receipt.mediaDurationMs,
            "delivery_duration_ms": receipt.deliveryDurationMs,
            "frames_sent": receipt.framesSent,
            "delivered_frames": receipt.deliveredFrames,
            "late_frames": receipt.lateFrames,
            "dropped_frames": receipt.droppedFrames
        ])
    }

    private func runMainSync<T: Sendable>(_ work: @escaping @MainActor @Sendable () -> T) -> T {
        if Thread.isMainThread {
            return MainActor.assumeIsolated(work)
        }
        let sem = DispatchSemaphore(value: 0)
        let box = QAResultBox<T>()
        DispatchQueue.main.async {
            box.value = MainActor.assumeIsolated(work)
            sem.signal()
        }
        sem.wait()
        return box.value!
    }
}
