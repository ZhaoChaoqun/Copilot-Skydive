import CoreAudio
import Darwin
import Foundation

// MARK: - AudioDeviceBucket

/// Per-device acoustic route bucket isolating Owner voiceprint prototypes across microphones
/// with incompatible frequency response / codec profiles (e.g. 24 kHz built-in mic vs 8 kHz AirPods HFP).
public enum AudioDeviceBucket: Hashable, Codable, Sendable, Equatable {
    case builtInMic
    case airPodsOrBluetoothHFP
    case externalUSB(uid: String)
    case virtualOrOther(uid: String)
    /// Fail-safe bucket returned whenever CoreAudio route lookup fails or yields an unknown device.
    /// Never shares calibration with `.builtInMic` so scoring stays `.unknown / .low`.
    case unknown

    /// Stable canonical string key used in JSON persistence and telemetry.
    public var bucketKey: String {
        switch self {
        case .builtInMic:
            return "built_in_mic"
        case .airPodsOrBluetoothHFP:
            return "bluetooth_hfp"
        case .externalUSB(let uid):
            return "external_usb:\(Self.sanitizeUID(uid))"
        case .virtualOrOther(let uid):
            return "other:\(Self.sanitizeUID(uid))"
        case .unknown:
            return "unknown_device"
        }
    }

    /// Classifies an audio input route from CoreAudio metadata into an isolated `AudioDeviceBucket`.
    public static func classify(
        deviceName: String?,
        transportType: UInt32?,
        uid: String?
    ) -> AudioDeviceBucket {
        let trimmedName = (deviceName ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedUID = (uid ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowerName = trimmedName.lowercased()
        let resolvedUID = Self.sanitizeUID(!trimmedUID.isEmpty ? trimmedUID : trimmedName)

        if let transport = transportType {
            switch transport {
            case kAudioDeviceTransportTypeBuiltIn:
                return .builtInMic
            case kAudioDeviceTransportTypeBluetooth,
                 kAudioDeviceTransportTypeBluetoothLE:
                return .airPodsOrBluetoothHFP
            case kAudioDeviceTransportTypeUSB,
                 kAudioDeviceTransportTypeFireWire,
                 kAudioDeviceTransportTypeThunderbolt,
                 kAudioDeviceTransportTypeDisplayPort,
                 kAudioDeviceTransportTypeHDMI:
                return .externalUSB(uid: resolvedUID)
            default:
                break
            }
        }

        if lowerName.contains("airpods")
            || lowerName.contains("bluetooth")
            || lowerName.contains("hands-free")
            || lowerName.contains("beats") {
            return .airPodsOrBluetoothHFP
        }
        if lowerName.contains("macbook")
            || lowerName.contains("built-in")
            || lowerName.contains("internal") {
            return .builtInMic
        }
        if lowerName.contains("usb") {
            return .externalUSB(uid: resolvedUID)
        }
        if trimmedName.isEmpty && trimmedUID.isEmpty {
            return .unknown
        }
        return .virtualOrOther(uid: resolvedUID)
    }

    /// Maps a CoreAudio default-input lookup outcome to a bucket.
    /// Fail-safe: on non-`noErr` status or `kAudioObjectUnknown`, returns `.unknown` (NEVER `.builtInMic`).
    public static func resolveFromCoreAudioQuery(
        status: OSStatus,
        deviceID: AudioDeviceID,
        deviceName: String?,
        transportType: UInt32?,
        uid: String?
    ) -> AudioDeviceBucket {
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return .unknown
        }
        return classify(deviceName: deviceName, transportType: transportType, uid: uid)
    }

    /// Queries macOS CoreAudio for the current system default input device and maps it to a bucket.
    /// Fail-safe: returns `.unknown` (never `.builtInMic`) if CoreAudio lookup fails or returns unknown device.
    public static func currentDefaultInputDeviceBucket() -> AudioDeviceBucket {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var propSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        var defaultAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &defaultAddr,
            0,
            nil,
            &propSize,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return .unknown
        }

        var transport: UInt32 = 0
        var transportSize = UInt32(MemoryLayout<UInt32>.size)
        var transportAddr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let transportStatus = AudioObjectGetPropertyData(
            deviceID,
            &transportAddr,
            0,
            nil,
            &transportSize,
            &transport
        )

        let uid = readCFStringProperty(
            deviceID: deviceID,
            selector: kAudioDevicePropertyDeviceUID
        )
        let name = readCFStringProperty(
            deviceID: deviceID,
            selector: kAudioObjectPropertyName
        )

        return resolveFromCoreAudioQuery(
            status: status,
            deviceID: deviceID,
            deviceName: name,
            transportType: transportStatus == noErr ? transport : nil,
            uid: uid
        )
    }

    private static func readCFStringProperty(
        deviceID: AudioDeviceID,
        selector: AudioObjectPropertySelector
    ) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanagedString: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = withUnsafeMutablePointer(to: &unmanagedString) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let ref = unmanagedString else {
            return nil
        }
        return ref.takeRetainedValue() as String
    }

    private static func sanitizeUID(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "default" }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-:"))
        let cleaned = trimmed.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }
        return String(cleaned.prefix(96))
    }
}

// MARK: - Speaker Scoring Types

/// Speaker identity classification returned by `SpeakerProfileStore`.
public enum SpeakerLabel: Sendable, Equatable, Hashable {
    /// Matched the enrolled Owner voiceprint for the active device bucket.
    case owner
    /// Matched or assigned a session-scoped RAM-only anonymous non-owner cluster (`other_1`, `other_2`, ...).
    case other(Int)
    /// Device bucket uncalibrated, utterance ambiguous, or insufficient signal to classify.
    case unknown

    public var displayTag: String {
        switch self {
        case .owner:
            return "owner"
        case .other(let id):
            return "other_\(id)"
        case .unknown:
            return "unknown"
        }
    }
}

/// Soft confidence tier returned by `SpeakerProfileStore`.
/// Safety invariant: short utterances (`< 1000 ms`), uncalibrated devices, and overlapping speech
/// ALWAYS cap confidence at `.low` so downstream policy never hard-rejects valid commands.
public enum SpeakerMatchConfidence: String, Codable, Sendable, Equatable {
    case high
    case medium
    case low
}

/// Soft scoring output produced for every evaluated utterance.
public struct SpeakerMatchResult: Sendable, Equatable {
    public let speakerLabel: SpeakerLabel
    /// Best cosine similarity against Owner prototypes in `deviceBucket` (`0` when uncalibrated).
    public let similarity: Float
    public let confidence: SpeakerMatchConfidence
    public let isCalibratedForDevice: Bool
    public let voicedMs: Int
    public let deviceBucket: AudioDeviceBucket
    public let proximity: AcousticProximityMetrics
    public let overlapDetected: Bool

    public init(
        speakerLabel: SpeakerLabel,
        similarity: Float,
        confidence: SpeakerMatchConfidence,
        isCalibratedForDevice: Bool,
        voicedMs: Int,
        deviceBucket: AudioDeviceBucket,
        proximity: AcousticProximityMetrics = .unknown,
        overlapDetected: Bool = false
    ) {
        self.speakerLabel = speakerLabel
        self.similarity = similarity
        self.confidence = confidence
        self.isCalibratedForDevice = isCalibratedForDevice
        self.voicedMs = voicedMs
        self.deviceBucket = deviceBucket
        self.proximity = proximity
        self.overlapDetected = overlapDetected
    }
}

// MARK: - Owner Prototype & Persistence Schema (Zero Audio, Zero Transcripts)

/// Single L2-normalized 192-d Owner prototype vector persisted locally.
/// Privacy contract: contains ONLY numeric embedding floats + lightweight quality metadata.
public struct OwnerVoicePrototype: Codable, Sendable, Equatable {
    public let embedding: [Float]
    public let sampleCount: Int
    public let qualityScore: Float
    public let updatedAt: TimeInterval

    public init(
        embedding: [Float],
        sampleCount: Int = 1,
        qualityScore: Float = 1.0,
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.embedding = embedding
        self.sampleCount = max(1, sampleCount)
        self.qualityScore = min(1.0, max(0.0, qualityScore))
        self.updatedAt = updatedAt
    }
}

private struct PersistedDeviceProfile: Codable, Equatable {
    let bucketKey: String
    let bucket: AudioDeviceBucket
    var prototypes: [OwnerVoicePrototype]
}

private struct PersistedSpeakerProfilesPayload: Codable, Equatable {
    let schemaVersion: Int
    let updatedAt: TimeInterval
    let deviceBuckets: [String: PersistedDeviceProfile]
}

private struct SessionOtherCluster {
    let id: Int
    var centroid: [Float]
    var sampleCount: Int
    var updatedAt: TimeInterval
}

// MARK: - SpeakerProfileStore

/// Thread-safe, per-device isolated Owner multi-prototype voiceprint store with:
/// - Up to `K = 5` L2-normalized Owner prototypes per `AudioDeviceBucket` (quality-weighted EMA / diversity replacement);
/// - Short-lived session-scoped anonymous `other_N` clusters held strictly in RAM (never persisted);
/// - Zero-wizard silent auto-enrollment gated on `isWakeConfirmed && voicedMs >= 1500 && snrDB >= 15.0 && !isMixedSpeaker`;
/// - Soft scoring (`SpeakerMatchResult`) enforcing the safety invariant that `!isCalibratedForDevice` or `voicedMs < 1000`
///   ALWAYS returns `.low` confidence;
/// - Privacy-first local-only atomic persistence (`0600` POSIX permissions) to `~/.copilot-skydive/speaker-profiles.json`,
///   storing strictly 192-d float vectors + device bucket metadata (never raw PCM audio or transcripts).
public final class SpeakerProfileStore: @unchecked Sendable {
    public static let currentSchemaVersion = 1
    public static let defaultMaxPrototypesPerDevice = 5
    public static let defaultStorageRelativePath = ".copilot-skydive/speaker-profiles.json"

    public struct Configuration: Sendable, Equatable {
        /// Non-weakening hard safety floors enforced at both initialization and decision time.
        public static let hardFloorMinReliableVoicedMs: Int = 1_000
        public static let hardFloorAutoEnrollMinVoicedMs: Int = 1_500
        public static let hardFloorAutoEnrollMinSNRDB: Double = 15.0
        public static let defaultAutoEnrollConsistencyFloor: Float = 0.55
        public static let maxOwnerMediumThreshold: Float = 0.95
        public static let slidingWindowCoverageRequiredMs: Int = 2_000

        /// Maximum Owner prototypes retained per `AudioDeviceBucket` (`K = 5`).
        public var maxPrototypesPerDevice: Int
        /// High-confidence Owner cosine similarity threshold (default `0.62`).
        public var ownerHighThreshold: Float
        /// Medium-confidence Owner cosine similarity threshold (default `0.48`).
        public var ownerMediumThreshold: Float
        /// Upper cosine bound strictly below `ownerMediumThreshold` under which a calibrated, long,
        /// complete-coverage, single-speaker utterance is classified as high-confidence non-owner (`other_N`) (default `0.35`).
        public var nonOwnerHighConfidenceUpperBound: Float
        /// Minimum voiced duration (ms) required before confidence may rise above `.low` (hard floor `>= 1000`).
        public var minReliableVoicedMs: Int
        /// Minimum voiced duration (ms) required for silent auto-enrollment (hard floor `>= 1500`).
        public var autoEnrollMinVoicedMs: Int
        /// Minimum dynamic SNR (dB) required for silent auto-enrollment (hard floor `>= 15.0`).
        public var autoEnrollMinSNRDB: Double
        /// Cosine threshold above which a new Owner prototype merges via quality-weighted EMA
        /// into the nearest existing prototype instead of consuming a fresh diversity slot (default `0.85`).
        public var prototypeMergeCosineThreshold: Float
        /// Minimum cosine similarity to existing Owner prototypes required before silently adding/updating
        /// on an already-calibrated bucket. Always enforced strictly above `ownerMediumThreshold` and
        /// `>= max(ownerHighThreshold, 0.55)` so bystanders (e.g. cosine `0.40`) can NEVER poison the Owner profile.
        public var autoEnrollConsistencyThreshold: Float
        /// Cosine threshold for assigning a non-owner utterance to an existing RAM-only `other_N` cluster (default `0.55`).
        public var otherClusterCosineThreshold: Float
        /// Maximum RAM-only `other_N` clusters tracked per device bucket during a session (default `16`).
        public var maxOtherClustersPerDevice: Int

        public static let `default` = Configuration()

        public init(
            maxPrototypesPerDevice: Int = SpeakerProfileStore.defaultMaxPrototypesPerDevice,
            ownerHighThreshold: Float = EnvConfig.defaultSpeakerOwnerHighThreshold,
            ownerMediumThreshold: Float = EnvConfig.defaultSpeakerOwnerMediumThreshold,
            nonOwnerHighConfidenceUpperBound: Float = 0.35,
            minReliableVoicedMs: Int = Configuration.hardFloorMinReliableVoicedMs,
            autoEnrollMinVoicedMs: Int = Configuration.hardFloorAutoEnrollMinVoicedMs,
            autoEnrollMinSNRDB: Double = Configuration.hardFloorAutoEnrollMinSNRDB,
            prototypeMergeCosineThreshold: Float = 0.85,
            autoEnrollConsistencyThreshold: Float = EnvConfig.defaultSpeakerOwnerHighThreshold,
            otherClusterCosineThreshold: Float = 0.55,
            maxOtherClustersPerDevice: Int = 16
        ) {
            self.maxPrototypesPerDevice = max(1, maxPrototypesPerDevice)
            let safeHigh = ownerHighThreshold.isFinite
                ? min(1.0, max(0.0, ownerHighThreshold))
                : EnvConfig.defaultSpeakerOwnerHighThreshold
            let safeMedium = ownerMediumThreshold.isFinite
                ? min(safeHigh, min(Self.maxOwnerMediumThreshold, max(0.0, ownerMediumThreshold)))
                : min(safeHigh, EnvConfig.defaultSpeakerOwnerMediumThreshold)
            self.ownerHighThreshold = safeHigh
            self.ownerMediumThreshold = safeMedium

            // Mutually exclusive boundary: non-owner high-confidence bound MUST stay strictly < ownerMediumThreshold.
            let rawNonOwner = nonOwnerHighConfidenceUpperBound.isFinite ? nonOwnerHighConfidenceUpperBound : 0.35
            self.nonOwnerHighConfidenceUpperBound = Self.clampedNonOwnerUpperBound(
                rawNonOwner,
                ownerMediumThreshold: safeMedium
            )

            // Non-weakening hard safety floors: overrides can only tighten, never loosen.
            self.minReliableVoicedMs = max(Self.hardFloorMinReliableVoicedMs, minReliableVoicedMs)
            self.autoEnrollMinVoicedMs = max(Self.hardFloorAutoEnrollMinVoicedMs, autoEnrollMinVoicedMs)
            let safeSNR = autoEnrollMinSNRDB.isFinite ? autoEnrollMinSNRDB : Self.hardFloorAutoEnrollMinSNRDB
            self.autoEnrollMinSNRDB = max(Self.hardFloorAutoEnrollMinSNRDB, safeSNR)

            let safeMerge = prototypeMergeCosineThreshold.isFinite ? prototypeMergeCosineThreshold : 0.85
            self.prototypeMergeCosineThreshold = min(1.0, max(0.0, safeMerge))

            let rawConsistency = autoEnrollConsistencyThreshold.isFinite
                ? autoEnrollConsistencyThreshold
                : safeHigh
            self.autoEnrollConsistencyThreshold = Self.clampedConsistencyThreshold(
                rawConsistency,
                ownerHighThreshold: safeHigh,
                ownerMediumThreshold: safeMedium
            )

            let safeOther = otherClusterCosineThreshold.isFinite ? otherClusterCosineThreshold : 0.55
            self.otherClusterCosineThreshold = min(1.0, max(-1.0, safeOther))
            self.maxOtherClustersPerDevice = max(1, maxOtherClustersPerDevice)
        }

        internal static func clampedNonOwnerUpperBound(
            _ candidate: Float,
            ownerMediumThreshold: Float
        ) -> Float {
            let strictCeiling = max(-1.0, ownerMediumThreshold.nextDown)
            return min(strictCeiling, max(-1.0, candidate))
        }

        internal static func clampedConsistencyThreshold(
            _ candidate: Float,
            ownerHighThreshold: Float,
            ownerMediumThreshold: Float
        ) -> Float {
            let strictlyAboveMedium = min(1.0, ownerMediumThreshold.nextUp)
            let minimumFloor = min(1.0, max(strictlyAboveMedium, max(ownerHighThreshold, Self.defaultAutoEnrollConsistencyFloor)))
            return min(1.0, max(minimumFloor, candidate))
        }

        public static func from(config: EnvConfig) -> Configuration {
            Configuration(
                ownerHighThreshold: config.speakerOwnerHighThreshold,
                ownerMediumThreshold: config.speakerOwnerMediumThreshold,
                autoEnrollMinSNRDB: config.speakerAutoEnrollMinSNRDB
            )
        }
    }

    public let storageURL: URL
    public let configuration: Configuration

    /// Microsecond lock protecting in-memory profiles & RAM-only session clusters.
    /// Disk serialization and `fsync` NEVER run while holding `stateLock`.
    private let stateLock = NSLock()
    /// Serializes disk writes and deletes so storage and memory stay strictly atomic and ordered
    /// without blocking concurrent `score()` calls.
    private let ioQueue = DispatchQueue(label: "copilot.skydive.audio.speaker-profile-io", qos: .utility)

    private var deviceProfiles: [String: PersistedDeviceProfile] = [:]
    // Strictly RAM-only anonymous `other_N` clusters per device bucket (never serialized to disk).
    private var otherClustersByBucket: [String: [SessionOtherCluster]] = [:]
    private var nextOtherClusterID: Int = 1
    // Monotonic generation bumped immediately when `clearAllProfiles` / `clearAllProfilesAsync` is invoked
    // so pre-clear queued async auto-enrollment tasks can NEVER resurrect deleted profile files.
    private var _profileGeneration: UInt64 = 0

    public var currentProfileGeneration: UInt64 {
        stateLock.withLock { _profileGeneration }
    }

    public static func defaultStorageURL(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        homeDirectory.appendingPathComponent(defaultStorageRelativePath, isDirectory: false)
    }

    public init(
        storageURL: URL = SpeakerProfileStore.defaultStorageURL(),
        configuration: Configuration = .default,
        loadFromDisk: Bool = true
    ) {
        self.storageURL = storageURL
        self.configuration = configuration
        if loadFromDisk {
            self.loadPersistedProfilesIfPresent()
        }
    }

    // MARK: - Inspection

    /// Returns whether at least one Owner prototype is enrolled on any device bucket.
    public var hasAnyPrototypes: Bool {
        stateLock.withLock {
            deviceProfiles.values.contains { $0.bucket != .unknown && !$0.prototypes.isEmpty }
        }
    }

    /// Returns whether at least one Owner prototype is enrolled for `deviceBucket`.
    public func isCalibrated(for deviceBucket: AudioDeviceBucket) -> Bool {
        guard deviceBucket != .unknown else { return false }
        stateLock.lock()
        defer { stateLock.unlock() }
        return !(deviceProfiles[deviceBucket.bucketKey]?.prototypes.isEmpty ?? true)
    }

    /// Returns all enrolled Owner prototypes for `deviceBucket`.
    public func ownerPrototypes(for deviceBucket: AudioDeviceBucket) -> [OwnerVoicePrototype] {
        guard deviceBucket != .unknown else { return [] }
        stateLock.lock()
        defer { stateLock.unlock() }
        return deviceProfiles[deviceBucket.bucketKey]?.prototypes ?? []
    }

    /// Returns all device buckets currently holding enrolled Owner prototypes.
    public func calibratedDeviceBuckets() -> [AudioDeviceBucket] {
        stateLock.lock()
        defer { stateLock.unlock() }
        return deviceProfiles.values
            .filter { $0.bucket != .unknown && !$0.prototypes.isEmpty }
            .map(\.bucket)
    }

    /// Returns the number of RAM-only session `other_N` clusters currently tracked for `deviceBucket`.
    public func sessionOtherClusterCount(for deviceBucket: AudioDeviceBucket) -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return otherClustersByBucket[deviceBucket.bucketKey]?.count ?? 0
    }

    // MARK: - Silent Auto-Enrollment & Explicit Enrollment

    /// Evaluates a wake-confirmed candidate utterance for zero-wizard silent Owner enrollment.
    ///
    /// Enrolls ONLY when ALL quality, consistency, and durability gates pass:
    /// - `deviceBucket != .unknown`
    /// - `isWakeConfirmed == true`
    /// - `voicedMs >= max(1500, autoEnrollMinVoicedMs)`
    /// - `snrDB >= max(15.0, autoEnrollMinSNRDB)`
    /// - `!isMixedSpeaker && effectiveCompleteWindowCoverage` (when `hasCompleteWindowCoverage` is omitted/`nil`,
    ///   utterances with `voicedMs >= 2000` fail closed as `false` so partial sliding-window failures can never bypass protection)
    /// - `embedding` is a valid finite 192-d vector
    /// - When `deviceBucket` is already calibrated, similarity to existing prototypes is
    ///   `>= max(autoEnrollConsistencyThreshold, ownerHighThreshold, 0.55)` and strictly `> ownerMediumThreshold`
    /// - Atomic disk write + `fsync` succeeds BEFORE in-memory state is updated.
    ///
    /// Returns `true` iff the candidate was accepted AND durably committed to `storageURL`.
    @discardableResult
    public func recordAutoEnrollmentCandidate(
        embedding: [Float],
        deviceBucket: AudioDeviceBucket,
        voicedMs: Int,
        snrDB: Double,
        isWakeConfirmed: Bool,
        isMixedSpeaker: Bool = false,
        hasCompleteWindowCoverage: Bool? = nil,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        let minVoicedMs = max(Configuration.hardFloorAutoEnrollMinVoicedMs, configuration.autoEnrollMinVoicedMs)
        let minSNRDB = max(
            Configuration.hardFloorAutoEnrollMinSNRDB,
            configuration.autoEnrollMinSNRDB.isFinite ? configuration.autoEnrollMinSNRDB : Configuration.hardFloorAutoEnrollMinSNRDB
        )
        let effectiveCompleteCoverage = hasCompleteWindowCoverage ?? (voicedMs < Configuration.slidingWindowCoverageRequiredMs)

        guard deviceBucket != .unknown,
              isWakeConfirmed,
              !isMixedSpeaker,
              effectiveCompleteCoverage,
              voicedMs >= minVoicedMs,
              snrDB.isFinite,
              snrDB >= minSNRDB,
              embedding.count == SpeakerEmbeddingMath.embeddingDimension,
              let normalized = SpeakerEmbeddingMath.l2Normalize(embedding) else {
            return false
        }

        let quality = Self.computeQualityScore(voicedMs: voicedMs, snrDB: snrDB)
        let safeOwnerHigh = configuration.ownerHighThreshold.isFinite
            ? min(1.0, max(0.0, configuration.ownerHighThreshold))
            : EnvConfig.defaultSpeakerOwnerHighThreshold
        let safeOwnerMedium = configuration.ownerMediumThreshold.isFinite
            ? min(safeOwnerHigh, min(Configuration.maxOwnerMediumThreshold, max(0.0, configuration.ownerMediumThreshold)))
            : min(safeOwnerHigh, EnvConfig.defaultSpeakerOwnerMediumThreshold)
        let rawConsistency = configuration.autoEnrollConsistencyThreshold.isFinite
            ? configuration.autoEnrollConsistencyThreshold
            : safeOwnerHigh
        let consistencyFloor = Configuration.clampedConsistencyThreshold(
            rawConsistency,
            ownerHighThreshold: safeOwnerHigh,
            ownerMediumThreshold: safeOwnerMedium
        )

        return ioQueue.sync {
            stateLock.lock()
            let currentGen = _profileGeneration
            let snapshot = deviceProfiles
            stateLock.unlock()

            if let expectedGeneration, currentGen != expectedGeneration {
                return false
            }

            let key = deviceBucket.bucketKey
            let existing = snapshot[key]?.prototypes ?? []
            if !existing.isEmpty {
                let bestExistingSim = Self.maxSimilarity(normalized, against: existing)
                guard bestExistingSim >= consistencyFloor else {
                    return false
                }
            }

            var updated = snapshot
            Self.upsertOwnerPrototype(
                into: &updated,
                normalizedEmbedding: normalized,
                deviceBucket: deviceBucket,
                qualityScore: quality,
                configuration: configuration
            )

            do {
                try Self.persist(profiles: updated, to: storageURL)
            } catch {
                return false
            }

            stateLock.lock()
            // Guard against a concurrent `clearAllProfiles` invoked after the initial generation check.
            guard expectedGeneration == nil || _profileGeneration == expectedGeneration else {
                stateLock.unlock()
                _ = try? Self.removeStorageFileIfPresent(at: storageURL)
                return false
            }
            deviceProfiles = updated
            stateLock.unlock()
            return true
        }
    }

    /// Convenience overload consuming a `SpeakerWindowAnalysis` directly so partial sliding-window
    /// coverage or omitted VAD duration can never bypass enrollment safety gates.
    @discardableResult
    public func recordAutoEnrollmentCandidate(
        analysis: SpeakerWindowAnalysis,
        deviceBucket: AudioDeviceBucket,
        snrDB: Double,
        isWakeConfirmed: Bool,
        expectedGeneration: UInt64? = nil
    ) -> Bool {
        guard analysis.hasVerifiedVoicedDuration else { return false }
        return recordAutoEnrollmentCandidate(
            embedding: analysis.primaryEmbedding,
            deviceBucket: deviceBucket,
            voicedMs: analysis.voicedDurationMs,
            snrDB: snrDB,
            isWakeConfirmed: isWakeConfirmed,
            isMixedSpeaker: analysis.isMixedSpeaker,
            hasCompleteWindowCoverage: analysis.hasCompleteWindowCoverage,
            expectedGeneration: expectedGeneration
        )
    }

    /// Explicitly enrolls a verified Owner prototype into `deviceBucket` (e.g. user-initiated calibration
    /// or test setup), committing atomically to disk BEFORE updating memory.
    /// Returns `true` iff enrollment succeeded and was durably persisted.
    @discardableResult
    public func enrollOwnerPrototype(
        embedding: [Float],
        deviceBucket: AudioDeviceBucket,
        qualityScore: Float = 1.0
    ) -> Bool {
        guard deviceBucket != .unknown,
              embedding.count == SpeakerEmbeddingMath.embeddingDimension,
              let normalized = SpeakerEmbeddingMath.l2Normalize(embedding) else {
            return false
        }

        let clampedQuality = qualityScore.isFinite ? min(1.0, max(0.0, qualityScore)) : 1.0

        return ioQueue.sync {
            stateLock.lock()
            var updated = deviceProfiles
            stateLock.unlock()

            Self.upsertOwnerPrototype(
                into: &updated,
                normalizedEmbedding: normalized,
                deviceBucket: deviceBucket,
                qualityScore: clampedQuality,
                configuration: configuration
            )

            do {
                try Self.persist(profiles: updated, to: storageURL)
            } catch {
                return false
            }

            stateLock.lock()
            deviceProfiles = updated
            stateLock.unlock()
            return true
        }
    }

    // MARK: - Soft Scoring

    /// Scores an utterance embedding against the Owner prototypes enrolled for `deviceBucket`.
    /// Never performs disk I/O and never stalls on `ioQueue` (`fsync`).
    ///
    /// Enforces mandatory safety invariants at decision time:
    /// - If `deviceBucket == .unknown` or `!isCalibratedForDevice`, returns `.unknown`, `similarity = 0`, `confidence = .low`.
    /// - If `voicedMs < max(1000, minReliableVoicedMs)`, `overlapDetected`, or `!hasCompleteWindowCoverage`,
    ///   `confidence` is ALWAYS capped at `.low` and session `other_N` clusters are never mutated.
    /// - Non-owner high-confidence threshold is strictly `< ownerMediumThreshold` (mutually exclusive).
    public func score(
        embedding: [Float],
        deviceBucket: AudioDeviceBucket,
        voicedMs: Int,
        proximity: AcousticProximityMetrics = .unknown,
        overlapDetected: Bool = false,
        hasCompleteWindowCoverage: Bool? = nil
    ) -> SpeakerMatchResult {
        stateLock.lock()
        defer { stateLock.unlock() }

        let sanitizedVoicedMs = max(0, voicedMs)
        let key = deviceBucket.bucketKey
        let prototypes = (deviceBucket == .unknown) ? [] : (deviceProfiles[key]?.prototypes ?? [])
        let isCalibrated = !prototypes.isEmpty

        guard isCalibrated else {
            return SpeakerMatchResult(
                speakerLabel: .unknown,
                similarity: 0.0,
                confidence: .low,
                isCalibratedForDevice: false,
                voicedMs: sanitizedVoicedMs,
                deviceBucket: deviceBucket,
                proximity: proximity,
                overlapDetected: overlapDetected
            )
        }

        guard embedding.count == SpeakerEmbeddingMath.embeddingDimension,
              let normalized = SpeakerEmbeddingMath.l2Normalize(embedding) else {
            return SpeakerMatchResult(
                speakerLabel: .unknown,
                similarity: 0.0,
                confidence: .low,
                isCalibratedForDevice: true,
                voicedMs: sanitizedVoicedMs,
                deviceBucket: deviceBucket,
                proximity: proximity,
                overlapDetected: overlapDetected
            )
        }

        let ownerSimilarity = Self.maxSimilarity(normalized, against: prototypes)
        let effectiveMinReliableMs = max(
            Configuration.hardFloorMinReliableVoicedMs,
            configuration.minReliableVoicedMs
        )
        let isReliableDuration = sanitizedVoicedMs >= effectiveMinReliableMs
        let effectiveCompleteCoverage = hasCompleteWindowCoverage ?? (sanitizedVoicedMs < Configuration.slidingWindowCoverageRequiredMs)
        let safetyForcesLowConfidence = !isReliableDuration || overlapDetected || !effectiveCompleteCoverage

        let ownerHigh = configuration.ownerHighThreshold.isFinite
            ? min(1.0, max(0.0, configuration.ownerHighThreshold))
            : EnvConfig.defaultSpeakerOwnerHighThreshold
        let ownerMedium = configuration.ownerMediumThreshold.isFinite
            ? min(ownerHigh, min(Configuration.maxOwnerMediumThreshold, max(0.0, configuration.ownerMediumThreshold)))
            : min(ownerHigh, EnvConfig.defaultSpeakerOwnerMediumThreshold)
        let rawNonOwner = configuration.nonOwnerHighConfidenceUpperBound.isFinite
            ? configuration.nonOwnerHighConfidenceUpperBound
            : 0.35
        let nonOwnerUpper = Configuration.clampedNonOwnerUpperBound(
            rawNonOwner,
            ownerMediumThreshold: ownerMedium
        )

        let label: SpeakerLabel
        let rawConfidence: SpeakerMatchConfidence

        if ownerSimilarity >= ownerHigh {
            label = .owner
            rawConfidence = .high
        } else if ownerSimilarity >= ownerMedium {
            label = .owner
            rawConfidence = .medium
        } else if ownerSimilarity <= nonOwnerUpper && ownerSimilarity < ownerMedium {
            if !safetyForcesLowConfidence {
                let clusterID = assignOrUpdateOtherClusterLocked(
                    normalizedEmbedding: normalized,
                    bucketKey: key
                )
                label = .other(clusterID)
                rawConfidence = .high
            } else {
                // Do not pollute session `other_N` clusters with short (<1000 ms), mixed, or incomplete-window utterances.
                label = .unknown
                rawConfidence = .low
            }
        } else {
            // Grey zone strictly between `nonOwnerUpper` and `ownerMedium`.
            label = .unknown
            rawConfidence = .low
        }

        let finalConfidence: SpeakerMatchConfidence = safetyForcesLowConfidence ? .low : rawConfidence

        return SpeakerMatchResult(
            speakerLabel: label,
            similarity: ownerSimilarity,
            confidence: finalConfidence,
            isCalibratedForDevice: true,
            voicedMs: sanitizedVoicedMs,
            deviceBucket: deviceBucket,
            proximity: proximity,
            overlapDetected: overlapDetected
        )
    }

    /// Convenience overload scoring directly from a `SpeakerWindowAnalysis`.
    public func score(
        analysis: SpeakerWindowAnalysis,
        deviceBucket: AudioDeviceBucket,
        proximity: AcousticProximityMetrics = .unknown
    ) -> SpeakerMatchResult {
        score(
            embedding: analysis.primaryEmbedding,
            deviceBucket: deviceBucket,
            voicedMs: analysis.hasVerifiedVoicedDuration ? analysis.voicedDurationMs : 0,
            proximity: proximity,
            overlapDetected: analysis.overlapDetected,
            hasCompleteWindowCoverage: analysis.hasCompleteWindowCoverage
        )
    }

    // MARK: - Reset & Session Lifecycle

    /// Clears RAM-only session anonymous `other_N` clusters while preserving persisted Owner prototypes.
    public func resetSessionClusters() {
        stateLock.lock()
        defer { stateLock.unlock() }
        otherClustersByBucket.removeAll()
        nextOtherClusterID = 1
    }

    /// One-click reset removing the local persistence file from disk FIRST and clearing in-memory
    /// Owner prototypes & RAM `other_N` clusters ONLY after disk removal succeeds.
    /// Immediately bumps `currentProfileGeneration` so any pre-clear queued async auto-enrollment
    /// task cannot resurrect the deleted file.
    /// Returns `false` (leaving memory in sync with disk) if the on-disk file cannot be deleted.
    @discardableResult
    public func clearAllProfiles() -> Bool {
        stateLock.withLock { _profileGeneration &+= 1 }
        return ioQueue.sync {
            performClearAllLockedOnIOQueue()
        }
    }

    /// Non-blocking off-main-actor variant of `clearAllProfiles()` executing disk deletion on `ioQueue`
    /// while bumping `currentProfileGeneration` synchronously at invocation time to fence off any
    /// pre-clear queued auto-enrollment tasks.
    public func clearAllProfilesAsync(completion: @escaping @Sendable (Bool) -> Void) {
        stateLock.withLock { _profileGeneration &+= 1 }
        ioQueue.async { [weak self] in
            guard let self else {
                completion(false)
                return
            }
            let ok = self.performClearAllLockedOnIOQueue()
            completion(ok)
        }
    }

    private func performClearAllLockedOnIOQueue() -> Bool {
        do {
            try Self.removeStorageFileIfPresent(at: storageURL)
        } catch {
            return false
        }

        stateLock.lock()
        deviceProfiles.removeAll()
        otherClustersByBucket.removeAll()
        nextOtherClusterID = 1
        stateLock.unlock()
        return true
    }

    /// Removes all Owner prototypes and session `other_N` clusters for a single `AudioDeviceBucket`,
    /// committing the disk update/deletion FIRST so memory never diverges from disk on I/O failure.
    @discardableResult
    public func clearProfiles(forDeviceBucket deviceBucket: AudioDeviceBucket) -> Bool {
        ioQueue.sync {
            let key = deviceBucket.bucketKey
            stateLock.lock()
            var updated = deviceProfiles
            stateLock.unlock()

            updated.removeValue(forKey: key)

            do {
                if updated.isEmpty {
                    try Self.removeStorageFileIfPresent(at: storageURL)
                } else {
                    try Self.persist(profiles: updated, to: storageURL)
                }
            } catch {
                return false
            }

            stateLock.lock()
            deviceProfiles = updated
            otherClustersByBucket.removeValue(forKey: key)
            stateLock.unlock()
            return true
        }
    }

    /// Explicitly flushes current Owner prototypes to disk with atomic POSIX `0600` permissions
    /// without holding `stateLock` across disk I/O or `fsync`.
    public func save() throws {
        try ioQueue.sync {
            stateLock.lock()
            let snapshot = deviceProfiles
            stateLock.unlock()
            try Self.persist(profiles: snapshot, to: storageURL)
        }
    }

    // MARK: - Internal Prototype & Cluster Management

    private static func upsertOwnerPrototype(
        into profiles: inout [String: PersistedDeviceProfile],
        normalizedEmbedding: [Float],
        deviceBucket: AudioDeviceBucket,
        qualityScore: Float,
        configuration: Configuration
    ) {
        let now = Date().timeIntervalSince1970
        let key = deviceBucket.bucketKey
        var profile = profiles[key] ?? PersistedDeviceProfile(
            bucketKey: key,
            bucket: deviceBucket,
            prototypes: []
        )

        var bestIndex: Int?
        var bestSim: Float = -1.0
        for (idx, proto) in profile.prototypes.enumerated() {
            let sim = SpeakerEmbeddingMath.cosineSimilarity(normalizedEmbedding, proto.embedding)
            if sim > bestSim {
                bestSim = sim
                bestIndex = idx
            }
        }

        if let idx = bestIndex, bestSim >= configuration.prototypeMergeCosineThreshold {
            profile.prototypes[idx] = Self.emaUpdatedPrototype(
                existing: profile.prototypes[idx],
                incoming: normalizedEmbedding,
                incomingQuality: qualityScore,
                now: now
            )
        } else if profile.prototypes.count < configuration.maxPrototypesPerDevice {
            profile.prototypes.append(
                OwnerVoicePrototype(
                    embedding: normalizedEmbedding,
                    sampleCount: 1,
                    qualityScore: qualityScore,
                    updatedAt: now
                )
            )
        } else {
            // Bucket already holds K prototypes and incoming vector represents a distinct vocal condition:
            // replace the weakest-supported prototype (lowest quality * log1p(sampleCount), oldest tie-break).
            let replaceIndex = Self.selectReplacementIndex(in: profile.prototypes)
            profile.prototypes[replaceIndex] = OwnerVoicePrototype(
                embedding: normalizedEmbedding,
                sampleCount: 1,
                qualityScore: qualityScore,
                updatedAt: now
            )
        }

        profiles[key] = profile
    }

    private func assignOrUpdateOtherClusterLocked(
        normalizedEmbedding: [Float],
        bucketKey: String
    ) -> Int {
        let now = Date().timeIntervalSince1970
        var clusters = otherClustersByBucket[bucketKey] ?? []

        var bestIdx: Int?
        var bestSim: Float = -1.0
        for (idx, cluster) in clusters.enumerated() {
            let sim = SpeakerEmbeddingMath.cosineSimilarity(normalizedEmbedding, cluster.centroid)
            if sim > bestSim {
                bestSim = sim
                bestIdx = idx
            }
        }

        if let idx = bestIdx, bestSim >= configuration.otherClusterCosineThreshold {
            let existing = clusters[idx]
            let alpha: Float = 0.25
            let blended = zip(existing.centroid, normalizedEmbedding).map { (1.0 - alpha) * $0 + alpha * $1 }
            clusters[idx].centroid = SpeakerEmbeddingMath.l2Normalize(blended) ?? existing.centroid
            clusters[idx].sampleCount += 1
            clusters[idx].updatedAt = now
            otherClustersByBucket[bucketKey] = clusters
            return existing.id
        }

        let newID = nextOtherClusterID
        nextOtherClusterID += 1
        if clusters.count >= configuration.maxOtherClustersPerDevice {
            if let oldestIdx = clusters.indices.min(by: { clusters[$0].updatedAt < clusters[$1].updatedAt }) {
                clusters.remove(at: oldestIdx)
            }
        }
        clusters.append(
            SessionOtherCluster(
                id: newID,
                centroid: normalizedEmbedding,
                sampleCount: 1,
                updatedAt: now
            )
        )
        otherClustersByBucket[bucketKey] = clusters
        return newID
    }

    private static func emaUpdatedPrototype(
        existing: OwnerVoicePrototype,
        incoming: [Float],
        incomingQuality: Float,
        now: TimeInterval
    ) -> OwnerVoicePrototype {
        // Quality-weighted EMA: higher quality utterances carry more weight (alpha in [0.15, 0.35]),
        // tapering slightly as sample support grows so well-established centroids stay stable.
        let supportDampening = Float(1.0 / sqrt(Double(min(existing.sampleCount, 16))))
        let rawAlpha = (0.15 + 0.20 * incomingQuality) * max(0.5, supportDampening)
        let alpha = min(0.35, max(0.10, rawAlpha))

        let blended = zip(existing.embedding, incoming).map { (1.0 - alpha) * $0 + alpha * $1 }
        let normalized = SpeakerEmbeddingMath.l2Normalize(blended) ?? existing.embedding
        let updatedQuality = min(1.0, max(existing.qualityScore, (1.0 - alpha) * existing.qualityScore + alpha * incomingQuality))

        return OwnerVoicePrototype(
            embedding: normalized,
            sampleCount: existing.sampleCount + 1,
            qualityScore: updatedQuality,
            updatedAt: now
        )
    }

    private static func selectReplacementIndex(in prototypes: [OwnerVoicePrototype]) -> Int {
        var weakestIndex = 0
        var weakestRank = Double.greatestFiniteMagnitude
        var weakestTime = Double.greatestFiniteMagnitude

        for (idx, proto) in prototypes.enumerated() {
            let rank = Double(proto.qualityScore) * log1p(Double(proto.sampleCount))
            if rank < weakestRank || (abs(rank - weakestRank) < 1e-9 && proto.updatedAt < weakestTime) {
                weakestRank = rank
                weakestTime = proto.updatedAt
                weakestIndex = idx
            }
        }
        return weakestIndex
    }

    private static func maxSimilarity(
        _ embedding: [Float],
        against prototypes: [OwnerVoicePrototype]
    ) -> Float {
        var best: Float = -1.0
        for proto in prototypes {
            let sim = SpeakerEmbeddingMath.cosineSimilarity(embedding, proto.embedding)
            if sim > best {
                best = sim
            }
        }
        return best
    }

    private static func computeQualityScore(voicedMs: Int, snrDB: Double) -> Float {
        let snrComponent = min(1.0, max(0.0, (snrDB - 15.0) / 15.0))
        let durationComponent = min(1.0, max(0.0, Double(voicedMs - 1_500) / 2_500.0))
        return Float(0.4 + 0.4 * snrComponent + 0.2 * durationComponent)
    }

    // MARK: - Privacy-First Atomic 0600 Persistence

    private func loadPersistedProfilesIfPresent() {
        ioQueue.sync {
            guard FileManager.default.fileExists(atPath: storageURL.path),
                  let data = try? Data(contentsOf: storageURL),
                  let payload = try? JSONDecoder().decode(PersistedSpeakerProfilesPayload.self, from: data),
                  payload.schemaVersion == Self.currentSchemaVersion else {
                return
            }

            var validated: [String: PersistedDeviceProfile] = [:]
            for (key, profile) in payload.deviceBuckets where profile.bucket != .unknown {
                let validProtos: [OwnerVoicePrototype] = profile.prototypes.compactMap { proto in
                    guard proto.embedding.count == SpeakerEmbeddingMath.embeddingDimension,
                          let normalized = SpeakerEmbeddingMath.l2Normalize(proto.embedding) else {
                        return nil
                    }
                    return OwnerVoicePrototype(
                        embedding: normalized,
                        sampleCount: proto.sampleCount,
                        qualityScore: proto.qualityScore,
                        updatedAt: proto.updatedAt
                    )
                }
                if !validProtos.isEmpty {
                    let capped = Array(validProtos.prefix(configuration.maxPrototypesPerDevice))
                    validated[key] = PersistedDeviceProfile(
                        bucketKey: key,
                        bucket: profile.bucket,
                        prototypes: capped
                    )
                }
            }

            stateLock.lock()
            deviceProfiles = validated
            stateLock.unlock()
        }
    }

    private static func persist(
        profiles: [String: PersistedDeviceProfile],
        to destinationURL: URL
    ) throws {
        let payload = PersistedSpeakerProfilesPayload(
            schemaVersion: Self.currentSchemaVersion,
            updatedAt: Date().timeIntervalSince1970,
            deviceBuckets: profiles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(payload)
        try Self.atomicWritePOSIX0600(data: data, to: destinationURL)
    }

    private static func removeStorageFileIfPresent(at url: URL) throws {
        let result = url.path.withCString { Darwin.unlink($0) }
        if result != 0 {
            let err = errno
            if err == ENOENT {
                return
            }
            throw POSIXError(POSIXErrorCode(rawValue: err) ?? .EIO)
        }
    }

    /// Writes `data` atomically to `destinationURL` ensuring POSIX `0600` permissions from file creation
    /// (zero window where voiceprint embeddings are ever world- or group-readable).
    internal static func atomicWritePOSIX0600(data: Data, to destinationURL: URL) throws {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        let tempName = ".\(destinationURL.lastPathComponent).tmp.\(UUID().uuidString)"
        let tempURL = parentDir.appendingPathComponent(tempName, isDirectory: false)
        let mode: mode_t = S_IRUSR | S_IWUSR // 0o600

        let fd = tempURL.path.withCString { cPath in
            Darwin.open(cPath, O_WRONLY | O_CREAT | O_EXCL, mode)
        }
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }

        var writeFailed = false
        var isClosed = false
        defer {
            if !isClosed {
                _ = Darwin.close(fd)
            }
            if writeFailed {
                _ = tempURL.path.withCString { Darwin.unlink($0) }
            }
        }

        do {
            try data.withUnsafeBytes { rawBuffer in
                guard let base = rawBuffer.baseAddress else { return }
                var bytesWritten = 0
                let totalBytes = rawBuffer.count
                while bytesWritten < totalBytes {
                    let result = Darwin.write(fd, base.advanced(by: bytesWritten), totalBytes - bytesWritten)
                    if result < 0 {
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    bytesWritten += result
                }
            }
            // Enforce exact 0600 regardless of process umask.
            if Darwin.fchmod(fd, mode) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            if Darwin.fsync(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            isClosed = true
            if Darwin.close(fd) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            writeFailed = true
            throw error
        }

        let renameStatus = tempURL.path.withCString { src in
            destinationURL.path.withCString { dst in
                Darwin.rename(src, dst)
            }
        }
        guard renameStatus == 0 else {
            writeFailed = true
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
