import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Local App Entity Models & Catalog

/// Verified installed macOS application target authorized for zero-side-effect local `NSWorkspace` prep.
public struct LocalPrepAppTarget: Sendable, Equatable, Hashable {
    public let canonicalName: String
    public let bundleID: String
    public let appURL: URL
    public let matchedAlias: String

    public init(
        canonicalName: String,
        bundleID: String,
        appURL: URL,
        matchedAlias: String
    ) {
        self.canonicalName = canonicalName
        self.bundleID = bundleID
        self.appURL = appURL
        self.matchedAlias = matchedAlias
    }
}

/// Discovered macOS `.app` bundle metadata used for strict Guardrail #2 local entity verification.
public struct InstalledAppRecord: Sendable, Equatable, Hashable {
    public let canonicalName: String
    public let bundleID: String
    public let appURL: URL
    public let alternateNames: [String]

    public init(
        canonicalName: String,
        bundleID: String,
        appURL: URL,
        alternateNames: [String] = []
    ) {
        self.canonicalName = canonicalName
        self.bundleID = bundleID
        self.appURL = appURL
        self.alternateNames = alternateNames
    }
}

/// Strict local macOS application catalog scanning `/Applications`, `/System/Applications`,
/// `/System/Applications/Utilities`, and `~/Applications` (plus Finder in CoreServices).
/// Resolves bilingual aliases ONLY when a real installed `.app` bundle matches — never guessing
/// or fuzzy-matching garbled ASR tokens such as `"tings"`.
public final class LocalInstalledAppCatalog: @unchecked Sendable {
    private struct AliasRule: Sendable {
        let alias: String
        let canonicalNames: [String]
        let bundleIDs: [String]
    }

    private struct ResolvedAliasEntry: Sendable {
        let alias: String
        let record: InstalledAppRecord
    }

    private static let bilingualAliasRules: [AliasRule] = [
        // Distinct product variants must never cross-alias (e.g. "Microsoft Teams classic" != teams2).
        AliasRule(
            alias: "microsoft teams classic",
            canonicalNames: ["Microsoft Teams classic"],
            bundleIDs: ["com.microsoft.teams"]
        ),
        AliasRule(
            alias: "microsoft teams",
            canonicalNames: ["Microsoft Teams", "Microsoft Teams (work or school)", "Microsoft Teams classic"],
            bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"]
        ),
        AliasRule(
            alias: "ms teams",
            canonicalNames: ["Microsoft Teams", "Microsoft Teams (work or school)", "Microsoft Teams classic"],
            bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"]
        ),
        AliasRule(
            alias: "teams",
            canonicalNames: ["Microsoft Teams", "Microsoft Teams (work or school)", "Microsoft Teams classic"],
            bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"]
        ),
        AliasRule(
            alias: "google chrome",
            canonicalNames: ["Google Chrome"],
            bundleIDs: ["com.google.Chrome"]
        ),
        AliasRule(
            alias: "谷歌浏览器",
            canonicalNames: ["Google Chrome"],
            bundleIDs: ["com.google.Chrome"]
        ),
        AliasRule(
            alias: "chrome",
            canonicalNames: ["Google Chrome"],
            bundleIDs: ["com.google.Chrome"]
        ),
        AliasRule(
            alias: "safari浏览器",
            canonicalNames: ["Safari"],
            bundleIDs: ["com.apple.Safari"]
        ),
        AliasRule(
            alias: "safari",
            canonicalNames: ["Safari"],
            bundleIDs: ["com.apple.Safari"]
        ),
        AliasRule(
            alias: "slack",
            canonicalNames: ["Slack"],
            bundleIDs: ["com.tinyspeck.slackmacgap"]
        ),
        AliasRule(
            alias: "apple mail",
            canonicalNames: ["Mail"],
            bundleIDs: ["com.apple.mail"]
        ),
        AliasRule(
            alias: "mail",
            canonicalNames: ["Mail"],
            bundleIDs: ["com.apple.mail"]
        ),
        AliasRule(
            alias: "apple notes",
            canonicalNames: ["Notes"],
            bundleIDs: ["com.apple.Notes"]
        ),
        AliasRule(
            alias: "notes",
            canonicalNames: ["Notes"],
            bundleIDs: ["com.apple.Notes"]
        ),
        AliasRule(
            alias: "备忘录",
            canonicalNames: ["Notes"],
            bundleIDs: ["com.apple.Notes"]
        ),
        AliasRule(
            alias: "calendar",
            canonicalNames: ["Calendar"],
            bundleIDs: ["com.apple.iCal"]
        ),
        AliasRule(
            alias: "日历",
            canonicalNames: ["Calendar"],
            bundleIDs: ["com.apple.iCal"]
        ),
        AliasRule(
            alias: "finder",
            canonicalNames: ["Finder"],
            bundleIDs: ["com.apple.finder"]
        ),
        AliasRule(
            alias: "访达",
            canonicalNames: ["Finder"],
            bundleIDs: ["com.apple.finder"]
        ),
        AliasRule(
            alias: "terminal",
            canonicalNames: ["Terminal"],
            bundleIDs: ["com.apple.Terminal"]
        ),
        AliasRule(
            alias: "终端",
            canonicalNames: ["Terminal"],
            bundleIDs: ["com.apple.Terminal"]
        ),
        AliasRule(
            alias: "wechat",
            canonicalNames: ["WeChat"],
            bundleIDs: ["com.tencent.xinWeChat"]
        ),
        AliasRule(
            alias: "weixin",
            canonicalNames: ["WeChat"],
            bundleIDs: ["com.tencent.xinWeChat"]
        ),
        AliasRule(
            alias: "微信",
            canonicalNames: ["WeChat"],
            bundleIDs: ["com.tencent.xinWeChat"]
        ),
        AliasRule(
            alias: "cursor",
            canonicalNames: ["Cursor"],
            bundleIDs: ["com.todesktop.230313mzl4w4u92"]
        ),
        AliasRule(
            alias: "visual studio code",
            canonicalNames: ["Visual Studio Code"],
            bundleIDs: ["com.microsoft.VSCode"]
        ),
        AliasRule(
            alias: "vs code",
            canonicalNames: ["Visual Studio Code"],
            bundleIDs: ["com.microsoft.VSCode"]
        ),
        AliasRule(
            alias: "vscode",
            canonicalNames: ["Visual Studio Code"],
            bundleIDs: ["com.microsoft.VSCode"]
        ),
    ]

    /// Explicit Chinese clause connectors / polite particles allowed immediately after a CJK app name
    /// without whitespace (e.g. `"打开微信然后查消息"` is valid, whereas `"打开微信读书然后查消息"` is NOT).
    private static let cjkAllowedFollowingPrefixes: [String] = [
        "然后", "并且", "顺便", "接着", "帮我", "一下吧", "一下",
        "再", "并", "给", "把", "查", "看", "发", "说", "写", "找", "搜",
        "吧", "啊", "呀", "呢", "哦"
    ]

    /// Standalone product-variant qualifiers that distinguish an uninstalled sibling edition
    /// (e.g. `"Microsoft Teams classic"`, `"Google Chrome Canary"`, `"Visual Studio Code Insiders"`).
    /// When such a qualifier immediately follows a matched app name, never fall back to the base edition.
    private static let productVariantQualifiers: Set<String> = [
        "classic", "canary", "insiders", "insider", "beta", "dev", "nightly", "preview",
        "lite", "pro", "enterprise", "studio", "reader"
    ]

    private struct Snapshot: Sendable {
        let apps: [InstalledAppRecord]
        let entries: [ResolvedAliasEntry]
    }

    private enum LoadState {
        case notLoaded
        case loading
        case loaded(Snapshot)
    }

    public static let live = LocalInstalledAppCatalog(asyncLoader: { discoverInstalledMacApps() })

    private let lock = NSLock()
    private let asyncLoader: (@Sendable () -> [InstalledAppRecord])?
    private var loadState: LoadState

    /// True once an immutable installed-app snapshot is published and ready for non-blocking lookup.
    public var isLoaded: Bool {
        lock.withLock {
            if case .loaded = loadState { return true }
            return false
        }
    }

    /// Non-blocking snapshot read; returns `[]` until `preloadInBackground()` publishes the catalog.
    public var installedApps: [InstalledAppRecord] {
        cachedSnapshot()?.apps ?? []
    }

    public init(installedApps: [InstalledAppRecord]) {
        self.asyncLoader = nil
        let snapshot = Snapshot(
            apps: installedApps,
            entries: Self.buildAliasIndex(from: installedApps)
        )
        self.loadState = .loaded(snapshot)
    }

    /// Creates a cold catalog that NEVER performs synchronous disk scans on hot paths.
    /// Call `preloadInBackground()` at session startup to populate its immutable snapshot asynchronously.
    public init(asyncLoader: @escaping @Sendable () -> [InstalledAppRecord]) {
        self.asyncLoader = asyncLoader
        self.loadState = .notLoaded
    }

    /// Asynchronously populates the immutable installed-app snapshot on a `.utility` background queue.
    /// Idempotent and non-blocking: hot paths never wait on disk I/O.
    public func preloadInBackground(
        qos: DispatchQoS.QoSClass = .utility,
        completion: (@Sendable () -> Void)? = nil
    ) {
        let shouldStart: Bool = lock.withLock {
            switch loadState {
            case .notLoaded:
                loadState = .loading
                return true
            case .loading, .loaded:
                return false
            }
        }
        guard shouldStart else {
            if isLoaded { completion?() }
            return
        }
        guard let loader = asyncLoader else {
            lock.withLock {
                loadState = .loaded(Snapshot(apps: [], entries: []))
            }
            completion?()
            return
        }
        DispatchQueue.global(qos: qos).async { [weak self] in
            let discovered = loader()
            let snapshot = Snapshot(
                apps: discovered,
                entries: Self.buildAliasIndex(from: discovered)
            )
            self?.lock.withLock {
                self?.loadState = .loaded(snapshot)
            }
            completion?()
        }
    }

    private func cachedSnapshot() -> Snapshot? {
        lock.withLock {
            if case .loaded(let snapshot) = loadState {
                return snapshot
            }
            return nil
        }
    }

    public static func discoverInstalledMacApps(fileManager: FileManager = .default) -> [InstalledAppRecord] {
        let homeApps = fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Applications", isDirectory: true)
        let searchDirectories: [URL] = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            homeApps
        ]

        var records: [InstalledAppRecord] = []
        var seenBundleIDs = Set<String>()

        func ingestAppBundle(at url: URL) {
            guard url.pathExtension.lowercased() == "app" else { return }
            guard let bundle = Bundle(url: url),
                  let bundleID = bundle.bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !bundleID.isEmpty else {
                return
            }
            let normalizedBundleID = bundleID.lowercased()
            guard seenBundleIDs.insert(normalizedBundleID).inserted else { return }

            let stemName = url.deletingPathExtension().lastPathComponent
            let displayName = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let bundleName = (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let canonical = (displayName?.isEmpty == false ? displayName! : nil)
                ?? (bundleName?.isEmpty == false ? bundleName! : nil)
                ?? stemName

            var alternates: [String] = []
            for candidate in [stemName, displayName, bundleName].compactMap({ $0 }) {
                if !candidate.isEmpty && candidate.lowercased() != canonical.lowercased() {
                    alternates.append(candidate)
                }
            }
            records.append(
                InstalledAppRecord(
                    canonicalName: canonical,
                    bundleID: bundleID,
                    appURL: url,
                    alternateNames: alternates
                )
            )
        }

        for dir in searchDirectories {
            guard let children = try? fileManager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            for item in children {
                if item.pathExtension.lowercased() == "app" {
                    ingestAppBundle(at: item)
                }
            }
        }

        let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app", isDirectory: true)
        if fileManager.fileExists(atPath: finderURL.path) {
            ingestAppBundle(at: finderURL)
        }

        return records
    }

    private static func buildAliasIndex(from apps: [InstalledAppRecord]) -> [ResolvedAliasEntry] {
        var byAlias: [String: InstalledAppRecord] = [:]
        var byBundleID: [String: InstalledAppRecord] = [:]
        var byCanonicalLower: [String: InstalledAppRecord] = [:]

        for app in apps {
            byBundleID[app.bundleID.lowercased()] = app
            byCanonicalLower[app.canonicalName.lowercased()] = app
            byAlias[app.canonicalName.lowercased()] = app
            for alt in app.alternateNames {
                let key = alt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !key.isEmpty && byAlias[key] == nil {
                    byAlias[key] = app
                }
            }
        }

        for rule in bilingualAliasRules {
            let matchedRecord: InstalledAppRecord? = rule.bundleIDs
                .compactMap { byBundleID[$0.lowercased()] }
                .first
                ?? rule.canonicalNames
                    .compactMap { byCanonicalLower[$0.lowercased()] }
                    .first
            if let record = matchedRecord {
                byAlias[rule.alias.lowercased()] = record
            }
        }

        return byAlias
            .map { ResolvedAliasEntry(alias: $0.key, record: $0.value) }
            .sorted { lhs, rhs in
                if lhs.alias.count != rhs.alias.count {
                    return lhs.alias.count > rhs.alias.count
                }
                return lhs.alias < rhs.alias
            }
    }

    /// Resolves an exact alias or installed app name strictly against the cached installed `.app` snapshot.
    /// Non-blocking: returns `nil` if the background preload has not finished yet.
    public func resolve(appName raw: String) -> LocalPrepAppTarget? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty, let snapshot = cachedSnapshot() else { return nil }
        guard let entry = snapshot.entries.first(where: { $0.alias == key }) else {
            return nil
        }
        return LocalPrepAppTarget(
            canonicalName: entry.record.canonicalName,
            bundleID: entry.record.bundleID,
            appURL: entry.record.appURL,
            matchedAlias: entry.alias
        )
    }

    /// Matches the longest verified installed app name at the start of `text` non-blockingly from the
    /// cached snapshot. Enforces Latin word boundaries AND CJK compound-name boundaries so an
    /// uninstalled compound app like `"打开微信读书然后查消息"` never falsely matches `"微信"`.
    public func matchLeadingApp(
        in text: String
    ) -> (target: LocalPrepAppTarget, matchedText: String, trailingRemainder: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let snapshot = cachedSnapshot() else { return nil }
        let lower = trimmed.lowercased()

        for entry in snapshot.entries {
            guard lower.hasPrefix(entry.alias) else { continue }
            guard let endIdx = trimmed.index(
                trimmed.startIndex,
                offsetBy: entry.alias.count,
                limitedBy: trimmed.endIndex
            ) else {
                continue
            }

            let remainder = String(trimmed[endIdx...])

            if let lastMatchedScalar = entry.alias.unicodeScalars.last,
               let nextScalar = remainder.unicodeScalars.first {
                // Enforce ASCII alphanumeric boundary so "code" never matches "codec" and "teams" never matches "teamspeak".
                if Self.isASCIIWordScalar(lastMatchedScalar) && Self.isASCIIWordScalar(nextScalar) {
                    continue
                }
                // Enforce CJK compound-noun boundary so "微信读书" never falsely matches installed "微信":
                // immediately following characters must be whitespace, punctuation, or an explicit connector/particle.
                if Self.isCJKScalar(lastMatchedScalar)
                    && !CharacterSet.whitespacesAndNewlines.contains(nextScalar)
                    && !CharacterSet.punctuationCharacters.contains(nextScalar) {
                    let startsWithAllowedConnector = Self.cjkAllowedFollowingPrefixes.contains {
                        remainder.hasPrefix($0)
                    }
                    if !startsWithAllowedConnector {
                        continue
                    }
                }
            }

            // Reject falling back to a base app when the speaker named an uninstalled product variant
            // directly after the app name without punctuation — including ASCII-to-CJK boundaries such as
            // "打开 Microsoft Teams classic然后查消息" or "Open Chrome Canary and search".
            let trimmedRemainder = remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            let leadingASCIIToken = String(
                trimmedRemainder.lowercased().unicodeScalars.prefix(while: Self.isASCIIWordScalar)
            )
            if !leadingASCIIToken.isEmpty,
               Self.productVariantQualifiers.contains(leadingASCIIToken) {
                continue
            }

            let matched = String(trimmed[..<endIdx])
            let target = LocalPrepAppTarget(
                canonicalName: entry.record.canonicalName,
                bundleID: entry.record.bundleID,
                appURL: entry.record.appURL,
                matchedAlias: entry.alias
            )
            return (target, matched, remainder)
        }
        return nil
    }

    private static func isASCIIWordScalar(_ scalar: Unicode.Scalar) -> Bool {
        (scalar.value >= 0x30 && scalar.value <= 0x39)
            || (scalar.value >= 0x41 && scalar.value <= 0x5A)
            || (scalar.value >= 0x61 && scalar.value <= 0x7A)
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }
}

// MARK: - Jev Decision & Optional On-Device SLM Contract

/// Distinguishes pure cancellation (`BRAKE_ONLY`) from compound cancellation + replacement goal
/// (`BRAKE_AND_STEER`, e.g. `"别发，改成明天下午再发"`).
public enum JevBrakeIntent: Sendable, Equatable {
    case none
    case brakeOnly(reason: String)
    case brakeAndSteer(reason: String, correctionText: String)
}

/// Decision emitted by the async sidecar `JevClauseDispatcher`.
public enum JevDecision: Sendable, Equatable {
    case hold(reason: String)
    case dispatchPrep(appTarget: LocalPrepAppTarget, clauseText: String, confidence: Double)
    case dispatchFull
    case steerCoalesce(bufferedText: String, shouldFlush: Bool)
    case brake(reason: String)
    case brakeAndSteer(reason: String, correctionText: String)
    case ignore(reason: String)

    public var telemetryKind: String {
        switch self {
        case .hold: return "hold"
        case .dispatchPrep: return "dispatch_prep"
        case .dispatchFull: return "dispatch_full"
        case .steerCoalesce: return "steer_coalesce"
        case .brake: return "brake"
        case .brakeAndSteer: return "brake_and_steer"
        case .ignore: return "ignore"
        }
    }
}

/// Immutable input snapshot evaluated by `JevClauseDispatcher` on each streaming partial.
public struct JevPartialInput: Sendable, Equatable {
    public let utteranceID: String
    public let text: String
    public let timestampMonotonic: TimeInterval
    public let utteranceStartedAtMonotonic: TimeInterval?
    public let isActiveTurn: Bool

    public init(
        utteranceID: String,
        text: String,
        timestampMonotonic: TimeInterval,
        utteranceStartedAtMonotonic: TimeInterval? = nil,
        isActiveTurn: Bool = false
    ) {
        self.utteranceID = utteranceID
        self.text = text
        self.timestampMonotonic = timestampMonotonic
        self.utteranceStartedAtMonotonic = utteranceStartedAtMonotonic
        self.isActiveTurn = isActiveTurn
    }
}

/// Ambiguous evaluation context passed to an optional on-device `<80ms` SLM scorer.
public struct JevSLMContext: Sendable, Equatable {
    public let partialText: String
    public let isActiveTurn: Bool
    public let utteranceElapsedMs: Double
    public let deterministicDecision: JevDecision
    public let candidateClause: String?

    public init(
        partialText: String,
        isActiveTurn: Bool,
        utteranceElapsedMs: Double,
        deterministicDecision: JevDecision,
        candidateClause: String? = nil
    ) {
        self.partialText = partialText
        self.isActiveTurn = isActiveTurn
        self.utteranceElapsedMs = utteranceElapsedMs
        self.deterministicDecision = deterministicDecision
        self.candidateClause = candidateClause
    }
}

/// Optional on-device SLM disambiguator protocol (`<80ms` budget, zero network calls).
public protocol JevSemanticScorer: Sendable {
    func disambiguate(_ context: JevSLMContext) async -> JevDecision?
}

#if canImport(FoundationModels)
/// Opt-in Apple `FoundationModels` on-device `<80ms` semantic disambiguator (macOS 26.0+).
/// Disabled by default (`SKYDIVE_JEV_SLM_ENABLED=false`) so cold SLM warmup never adds latency.
@available(macOS 26.0, *)
public struct AppleFoundationModelsJevScorer: JevSemanticScorer {
    public init() {}

    public func disambiguate(_ context: JevSLMContext) async -> JevDecision? {
        guard SystemLanguageModel.default.isAvailable else { return nil }
        let instructions = """
        Classify a live speech fragment into one token: HOLD, FLUSH, BRAKE, or IGNORE.
        HOLD: speaker is mid-clause or trailing on a connector.
        FLUSH: complete instruction ready to dispatch.
        BRAKE: user cancels, negates, or aborts.
        IGNORE: ambient filler.
        Output one uppercase word only.
        """
        let session = LanguageModelSession(model: .default, instructions: instructions)
        let options = GenerationOptions(temperature: 0.0, maximumResponseTokens: 8)
        let prompt = "active_turn=\(context.isActiveTurn) text=\(context.partialText)"
        guard let response = try? await session.respond(to: prompt, options: options) else {
            return nil
        }
        let token = response.content
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        switch token {
        case "BRAKE":
            return .brake(reason: "slm_negation")
        case "IGNORE":
            return .ignore(reason: "slm_filler")
        case "FLUSH":
            if context.isActiveTurn {
                return .steerCoalesce(bufferedText: context.partialText, shouldFlush: true)
            }
            return .dispatchFull
        case "HOLD":
            if context.isActiveTurn {
                return .steerCoalesce(bufferedText: context.partialText, shouldFlush: false)
            }
            return .hold(reason: "slm_hold")
        default:
            return nil
        }
    }
}
#endif

// MARK: - JevClauseDispatcher

/// Async sidecar partial-ASR semantic dispatcher enforcing the 4 Roundtable #3 safety guardrails:
/// 1. 2-Frame Stability (`>= 2` consecutive partial frames spanning `>= 250ms`) + Connector Boundary
///    (explicit connector OR `>= 2` trailing tokens beyond the verified app name).
/// 2. Strict Local Entity Match against real installed macOS `.app` bundles.
/// 3. Strict Zero-Side-Effect Whitelist (idempotent app open/focus ONLY; never commit/send/delete/type/click).
/// 4. Negation / Self-Correction Guard (`算了 / 别开 / 不要 / cancel / never mind / don't open` -> `.brake`).
///
/// Also manages Phase 3 bounded active-turn `STEER_COALESCE` (max `650ms`), while never delaying
/// short single-clause turns, `VoiceRouter` brake words, or Smart-Turn endpointing.
public final class JevClauseDispatcher: @unchecked Sendable {
    public static let defaultMinStableFrames: Int = 2
    public static let defaultMinStabilitySpanMs: Double = 250.0
    public static let defaultSLMTimeoutMs: Double = 80.0
    public static let defaultSteerCoalesceWindowMs: Double = 650.0

    private struct UtteranceStabilityState {
        var clauseKey: String?
        var firstSeenAt: TimeInterval?
        var consecutiveFrames: Int = 0
        var dispatchedBundleIDs: Set<String> = []
        var braked: Bool = false
    }

    private struct SteerCoalesceState {
        var fragments: [String] = []
        var utteranceIDs: [String] = []
        var firstBufferedAt: TimeInterval?

        var isEmpty: Bool { fragments.isEmpty }

        mutating func clear() {
            fragments.removeAll()
            utteranceIDs.removeAll()
            firstBufferedAt = nil
        }

        var combinedText: String {
            AzureTranscriptionClient.joinContinuationSegments(fragments)
        }
    }

    private final class SLMConcurrencyGate: @unchecked Sendable {
        private let lock = NSLock()
        private let maxConcurrent: Int
        private var inFlight: Int = 0
        private var maxObserved: Int = 0

        init(maxConcurrent: Int = 1) {
            self.maxConcurrent = max(1, maxConcurrent)
        }

        func tryAcquire() -> Bool {
            lock.withLock {
                guard inFlight < maxConcurrent else { return false }
                inFlight += 1
                if inFlight > maxObserved { maxObserved = inFlight }
                return true
            }
        }

        func release() {
            lock.withLock {
                inFlight = max(0, inFlight - 1)
            }
        }

        var currentInFlight: Int { lock.withLock { inFlight } }
        var peakObserved: Int { lock.withLock { maxObserved } }
    }

    private final class OnceContinuationBox<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<T?, Never>?

        init(_ continuation: CheckedContinuation<T?, Never>) {
            self.continuation = continuation
        }

        func resumeOnce(with value: T?) {
            let cont: CheckedContinuation<T?, Never>? = lock.withLock {
                let c = continuation
                continuation = nil
                return c
            }
            cont?.resume(returning: value)
        }
    }

    private let lock = NSLock()
    public let catalog: LocalInstalledAppCatalog
    public let minStableFrames: Int
    public let minStabilitySpanMs: Double
    public let slmEnabled: Bool
    public let slmTimeoutMs: Double
    public let steerCoalesceWindowMs: Double
    private let semanticScorer: (any JevSemanticScorer)?
    private let slmGate = SLMConcurrencyGate(maxConcurrent: 1)

    internal var activeSLMInFlightCountForTesting: Int { slmGate.currentInFlight }
    internal var peakSLMConcurrencyForTesting: Int { slmGate.peakObserved }

    private var utteranceStates: [String: UtteranceStabilityState] = [:]
    private var utteranceOrder: [String] = []
    private var steerCoalesce = SteerCoalesceState()

    public init(
        catalog: LocalInstalledAppCatalog = .live,
        minStableFrames: Int = JevClauseDispatcher.defaultMinStableFrames,
        minStabilitySpanMs: Double = JevClauseDispatcher.defaultMinStabilitySpanMs,
        slmEnabled: Bool = false,
        slmTimeoutMs: Double = JevClauseDispatcher.defaultSLMTimeoutMs,
        steerCoalesceWindowMs: Double = JevClauseDispatcher.defaultSteerCoalesceWindowMs,
        semanticScorer: (any JevSemanticScorer)? = nil
    ) {
        self.catalog = catalog
        // Hard non-weakening Guardrail #1 floors: >= 2 consecutive frames spanning >= 250ms.
        self.minStableFrames = max(Self.defaultMinStableFrames, minStableFrames)
        self.minStabilitySpanMs = max(Self.defaultMinStabilitySpanMs, minStabilitySpanMs)
        self.slmEnabled = slmEnabled
        self.slmTimeoutMs = max(1.0, slmTimeoutMs)
        self.steerCoalesceWindowMs = max(10.0, steerCoalesceWindowMs)
        if let semanticScorer {
            self.semanticScorer = semanticScorer
        } else if slmEnabled {
            #if canImport(FoundationModels)
            if #available(macOS 26.0, *) {
                self.semanticScorer = AppleFoundationModelsJevScorer()
            } else {
                self.semanticScorer = nil
            }
            #else
            self.semanticScorer = nil
            #endif
        } else {
            self.semanticScorer = nil
        }
    }

    // MARK: - Utterance Lifecycle

    public func resetUtterance(_ utteranceID: String) {
        guard !utteranceID.isEmpty else { return }
        lock.withLock {
            utteranceStates.removeValue(forKey: utteranceID)
            utteranceOrder.removeAll { $0 == utteranceID }
        }
    }

    public func resetAll() {
        lock.withLock {
            utteranceStates.removeAll()
            utteranceOrder.removeAll()
            steerCoalesce.clear()
        }
    }

    public var hasPendingSteerCoalesce: Bool {
        lock.withLock { !steerCoalesce.isEmpty }
    }

    @discardableResult
    public func flushPendingSteerCoalesce() -> (text: String, utteranceID: String?)? {
        lock.withLock {
            guard !steerCoalesce.isEmpty else { return nil }
            let combined = steerCoalesce.combinedText
            let uid = steerCoalesce.utteranceIDs.last
            steerCoalesce.clear()
            guard !combined.isEmpty else { return nil }
            return (combined, uid)
        }
    }

    public func cancelPendingSteerCoalesce() {
        lock.withLock {
            steerCoalesce.clear()
        }
    }

    // MARK: - Phase 1: Synchronous Fast Deterministic Partial Evaluation

    /// Evaluates a live partial hypothesis in `< 0.1ms` without blocking speech endpointing or `VoiceRouter`.
    public func evaluatePartial(_ input: JevPartialInput) -> JevDecision {
        let trimmed = input.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            resetStability(for: input.utteranceID)
            return .ignore(reason: "empty")
        }

        // Guardrail #4 (Highest Priority): Directive negation / self-correction immediately brakes and suppresses prep.
        let brakeIntent = Self.classifyBrakeIntent(trimmed)
        if brakeIntent != .none {
            lock.withLock {
                var state = utteranceStates[input.utteranceID] ?? UtteranceStabilityState()
                state.clauseKey = nil
                state.firstSeenAt = nil
                state.consecutiveFrames = 0
                state.braked = true
                storeUtteranceStateLocked(state, for: input.utteranceID)
                if input.isActiveTurn {
                    steerCoalesce.clear()
                }
            }
            switch brakeIntent {
            case .brakeOnly(let reason):
                return .brake(reason: reason)
            case .brakeAndSteer(let reason, let correctionText):
                return input.isActiveTurn
                    ? .brakeAndSteer(reason: reason, correctionText: correctionText)
                    : .brake(reason: reason)
            case .none:
                break
            }
        }

        // Active-turn partials never trigger local app prep (only brake or steer-coalesce telemetry).
        if input.isActiveTurn {
            if Self.isPureFiller(trimmed) {
                return .ignore(reason: "filler")
            }
            let incomplete = Self.looksLikeIncompleteSteeringFragment(trimmed)
            return .steerCoalesce(bufferedText: trimmed, shouldFlush: !incomplete)
        }

        // Non-actionable ambient filler while idle.
        if Self.isPureFiller(trimmed) {
            resetStability(for: input.utteranceID)
            return .ignore(reason: "filler")
        }

        // If this utterance was already braked by an earlier negation, stay braked.
        let alreadyBraked = lock.withLock { utteranceStates[input.utteranceID]?.braked == true }
        if alreadyBraked {
            return .brake(reason: "utterance_previously_braked")
        }

        // Guardrail #3: Strict Zero-Side-Effect Whitelist.
        // Reject commit-risk / side-effect intents immediately (pass through to normal full planner).
        if Self.startsWithSideEffectOrCommitVerb(trimmed) {
            resetStability(for: input.utteranceID)
            return .dispatchFull
        }

        // Parse leading idempotent open/launch/focus verb.
        guard let openClause = Self.stripLeadingOpenVerb(from: trimmed) else {
            // Non-open utterance (e.g. Q&A, general task) -> reset consecutive stability and passthrough.
            resetStability(for: input.utteranceID)
            return .dispatchFull
        }

        let afterVerb = openClause.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !afterVerb.isEmpty else {
            // Entity retracted (e.g. "打开 Teams 然后" -> "打开"): MUST reset consecutive stability!
            resetStability(for: input.utteranceID)
            return .hold(reason: "awaiting_app_name")
        }

        // Guardrail #2: Strict non-blocking Local Entity Match against cached installed macOS `.app` snapshot.
        guard let appMatch = catalog.matchLeadingApp(in: afterVerb) else {
            // Unresolved or garbled entity (e.g. "打开 tings 然后...", "打开微信读书然后查消息") MUST reset stability & `.hold`.
            resetStability(for: input.utteranceID)
            return .hold(reason: "unresolved_app_entity")
        }

        let clauseText = "\(openClause.verbText)\(openClause.separator)\(appMatch.matchedText)"
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clauseKey = "open:\(appMatch.target.bundleID.lowercased())"

        // Track strictly consecutive Clause-1 prefix stability across partial frames.
        let stabilitySnapshot = lock.withLock { () -> (frames: Int, elapsedMs: Double, alreadyDispatched: Bool) in
            var state = utteranceStates[input.utteranceID] ?? UtteranceStabilityState()
            if state.clauseKey == clauseKey, let firstSeen = state.firstSeenAt {
                state.consecutiveFrames += 1
                let elapsedMs = max(0.0, (input.timestampMonotonic - firstSeen) * 1000.0)
                storeUtteranceStateLocked(state, for: input.utteranceID)
                return (state.consecutiveFrames, elapsedMs, state.dispatchedBundleIDs.contains(appMatch.target.bundleID.lowercased()))
            } else {
                state.clauseKey = clauseKey
                state.firstSeenAt = input.timestampMonotonic
                state.consecutiveFrames = 1
                storeUtteranceStateLocked(state, for: input.utteranceID)
                return (1, 0.0, state.dispatchedBundleIDs.contains(appMatch.target.bundleID.lowercased()))
            }
        }

        // Guardrail #1: Connector Boundary OR >= 2 trailing tokens beyond the app name.
        // Single-clause turns ("打开 Chrome", "打开 Teams", "Open Chrome please") MUST pass through
        // directly to normal Smart-Turn without triggering sidecar Prep!
        let boundary = Self.inspectTrailingBoundary(appMatch.trailingRemainder)
        guard boundary.hasBoundary else {
            return .dispatchFull
        }

        if stabilitySnapshot.alreadyDispatched {
            return .dispatchFull
        }

        // Guardrail #1: Require >= 2 consecutive partial frames spanning >= 250ms.
        guard stabilitySnapshot.frames >= minStableFrames else {
            return .hold(reason: "awaiting_clause_stability")
        }
        guard stabilitySnapshot.elapsedMs + 1e-6 >= minStabilitySpanMs else {
            return .hold(reason: "awaiting_clause_stability_window")
        }

        lock.withLock {
            var state = utteranceStates[input.utteranceID] ?? UtteranceStabilityState()
            state.dispatchedBundleIDs.insert(appMatch.target.bundleID.lowercased())
            storeUtteranceStateLocked(state, for: input.utteranceID)
        }

        let confidence: Double = boundary.hasExplicitConnector ? 0.96 : 0.90
        return .dispatchPrep(
            appTarget: appMatch.target,
            clauseText: clauseText,
            confidence: confidence
        )
    }

    private func resetStability(for utteranceID: String) {
        guard !utteranceID.isEmpty else { return }
        lock.withLock {
            guard var state = utteranceStates[utteranceID] else { return }
            state.clauseKey = nil
            state.firstSeenAt = nil
            state.consecutiveFrames = 0
            storeUtteranceStateLocked(state, for: utteranceID)
        }
    }

    /// Async sidecar evaluation supporting optional on-device `<80ms` SLM disambiguation when
    /// `slmEnabled == true` and deterministic evaluation lands on an ambiguous `.hold` or `.steerCoalesce`.
    /// Never overrides `.brake`, never invents `.dispatchPrep` for unverified apps, caps concurrent SLM
    /// execution to `maxConcurrent = 1`, and returns `nil` strictly at timeout without blocking on slow tasks.
    public func evaluatePartialAsync(_ input: JevPartialInput) async -> JevDecision {
        let deterministic = evaluatePartial(input)
        guard slmEnabled, let scorer = semanticScorer else {
            return deterministic
        }

        let isAmbiguous: Bool
        switch deterministic {
        case .hold(let reason):
            // Never let SLM bypass Guardrail #2 (`unresolved_app_entity`) or Guardrail #1 stability.
            isAmbiguous = (reason != "unresolved_app_entity"
                && reason != "awaiting_clause_stability"
                && reason != "awaiting_clause_stability_window")
        case .steerCoalesce(_, shouldFlush: false):
            isAmbiguous = true
        default:
            isAmbiguous = false
        }
        guard isAmbiguous else {
            return deterministic
        }

        let elapsedMs: Double = input.utteranceStartedAtMonotonic.map {
            max(0.0, (input.timestampMonotonic - $0) * 1000.0)
        } ?? 0.0
        let context = JevSLMContext(
            partialText: input.text,
            isActiveTurn: input.isActiveTurn,
            utteranceElapsedMs: elapsedMs,
            deterministicDecision: deterministic,
            candidateClause: Self.extractActionableClausePrefix(from: input.text, catalog: catalog)
        )

        let timeoutNs = UInt64(max(1.0, slmTimeoutMs) * 1_000_000.0)
        let slmDecision = await runSLMWithNonBlockingTimeout(timeoutNanoseconds: timeoutNs) {
            await scorer.disambiguate(context)
        }
        guard let candidate = slmDecision else {
            return deterministic
        }

        // Safety post-check: SLM may NEVER invent `.dispatchPrep` outside deterministic Guardrails #1-#4.
        if case .dispatchPrep = candidate {
            return deterministic
        }
        return candidate
    }

    /// True non-blocking timeout with `maxConcurrent = 1`: returns `nil` strictly when `timeoutNanoseconds`
    /// elapses even if the underlying SLM call is uncooperative and does not observe cancellation, while
    /// keeping `slmGate` held until the detached worker actually exits so slow calls never pile up.
    private func runSLMWithNonBlockingTimeout<T: Sendable>(
        timeoutNanoseconds: UInt64,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        guard slmGate.tryAcquire() else {
            return nil
        }
        let gate = slmGate
        return await withCheckedContinuation { continuation in
            let box = OnceContinuationBox<T>(continuation)
            let worker = Task.detached(priority: .utility) {
                defer { gate.release() }
                let value = await operation()
                box.resumeOnce(with: value)
            }
            let deadline = DispatchTime.now() + .nanoseconds(Int(min(timeoutNanoseconds, UInt64(Int.max))))
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: deadline) {
                worker.cancel()
                box.resumeOnce(with: nil)
            }
        }
    }

    // MARK: - Phase 3: Active-Turn STEER_COALESCE

    /// Evaluates an admitted active-turn steering utterance.
    /// - Pure brakes (`"停"`, `"stop"`, `"别发"`) bypass coalesce immediately as `.brake`.
    /// - Compound brake+correction utterances (`"别发，改成明天下午再发"`) bypass coalesce as
    ///   `.brakeAndSteer` so the old pending commit is revoked AND the replacement goal is NOT swallowed.
    /// - Complete steering instructions flush immediately (`shouldFlush: true`, zero added latency).
    /// - Incomplete trailing-connector fragments hold briefly (up to `steerCoalesceWindowMs`, default `650ms`)
    ///   so rapid two-part steering arrives as ONE clean steering message.
    public func evaluateActiveTurnSteerFragment(
        _ text: String,
        utteranceID: String?,
        now: TimeInterval
    ) -> JevDecision {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .ignore(reason: "empty")
        }

        switch Self.classifyBrakeIntent(trimmed) {
        case .brakeOnly(let reason):
            cancelPendingSteerCoalesce()
            return .brake(reason: reason)
        case .brakeAndSteer(let reason, let correctionText):
            cancelPendingSteerCoalesce()
            return .brakeAndSteer(reason: reason, correctionText: correctionText)
        case .none:
            break
        }

        return lock.withLock {
            if let firstAt = steerCoalesce.firstBufferedAt,
               (now - firstAt) * 1000.0 >= steerCoalesceWindowMs {
                // Coalesce window already elapsed: combine and flush immediately.
                steerCoalesce.fragments.append(trimmed)
                if let uid = utteranceID, !uid.isEmpty { steerCoalesce.utteranceIDs.append(uid) }
                let combined = steerCoalesce.combinedText
                steerCoalesce.clear()
                return .steerCoalesce(bufferedText: combined, shouldFlush: true)
            }

            if steerCoalesce.isEmpty {
                if Self.looksLikeIncompleteSteeringFragment(trimmed) {
                    steerCoalesce.fragments = [trimmed]
                    steerCoalesce.utteranceIDs = utteranceID.flatMap { $0.isEmpty ? nil : [$0] } ?? []
                    steerCoalesce.firstBufferedAt = now
                    return .steerCoalesce(bufferedText: trimmed, shouldFlush: false)
                }
                return .steerCoalesce(bufferedText: trimmed, shouldFlush: true)
            } else {
                steerCoalesce.fragments.append(trimmed)
                if let uid = utteranceID, !uid.isEmpty { steerCoalesce.utteranceIDs.append(uid) }
                let combined = steerCoalesce.combinedText
                let stillIncomplete = Self.looksLikeIncompleteSteeringFragment(combined)
                let elapsedMs = steerCoalesce.firstBufferedAt.map { max(0.0, (now - $0) * 1000.0) } ?? steerCoalesceWindowMs
                if stillIncomplete && elapsedMs < steerCoalesceWindowMs && steerCoalesce.fragments.count < 3 {
                    return .steerCoalesce(bufferedText: combined, shouldFlush: false)
                }
                steerCoalesce.clear()
                return .steerCoalesce(bufferedText: combined, shouldFlush: true)
            }
        }
    }

    /// Remaining coalesce window (ms) for an active buffered steering fragment, or `0` if none buffered.
    public func remainingSteerCoalesceMs(now: TimeInterval) -> Double {
        lock.withLock {
            guard !steerCoalesce.isEmpty, let firstAt = steerCoalesce.firstBufferedAt else { return 0.0 }
            let elapsedMs = max(0.0, (now - firstAt) * 1000.0)
            return max(0.0, steerCoalesceWindowMs - elapsedMs)
        }
    }

    private func storeUtteranceStateLocked(_ state: UtteranceStabilityState, for utteranceID: String) {
        if utteranceStates[utteranceID] == nil {
            utteranceOrder.append(utteranceID)
            while utteranceOrder.count > 32 {
                let evicted = utteranceOrder.removeFirst()
                utteranceStates.removeValue(forKey: evicted)
            }
        }
        utteranceStates[utteranceID] = state
    }

    // MARK: - Phase 0A Continuous Clause Prefix Extractor & Shared Guardrail Helpers

    /// Extracts an actionable Clause-1 prefix from a continuous mid-utterance partial WITHOUT requiring
    /// trailing silence (used by Phase 0A `voice.partial_clause_timeline` telemetry).
    public static func extractActionableClausePrefix(
        from text: String,
        catalog: LocalInstalledAppCatalog = .live
    ) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !containsNegationOrCancel(trimmed) else { return nil }

        // 1. Open-app clause followed by explicit connector or >= 2 trailing tokens.
        if let openClause = stripLeadingOpenVerb(from: trimmed) {
            let afterVerb = openClause.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
            if let appMatch = catalog.matchLeadingApp(in: afterVerb) {
                let boundary = inspectTrailingBoundary(appMatch.trailingRemainder)
                if boundary.hasBoundary {
                    return "\(openClause.verbText)\(openClause.separator)\(appMatch.matchedText)"
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        // 2. General multi-clause boundary (CN/EN explicit clause connector after a substantive clause).
        let cnConnectors = ["然后", "并且", "顺便", "接着", "再帮我", "再把", "帮我", "再", "并", "给", "把"]
        for connector in cnConnectors {
            if let range = trimmed.range(of: connector) {
                let prefix = String(trimmed[..<range.lowerBound])
                    .trimmingCharacters(in: trailingClauseBoundaryTrimSet)
                let after = String(trimmed[range.upperBound...])
                    .trimmingCharacters(in: trailingClauseBoundaryTrimSet)
                let minPrefixChars = (connector.count >= 2) ? 4 : 4
                if prefix.count >= minPrefixChars && (!after.isEmpty || connector.count >= 2) {
                    return prefix
                }
            }
        }

        let lower = trimmed.lowercased()
        let enConnectors = [" and then ", " then ", " and "]
        for connector in enConnectors {
            if let range = lower.range(of: connector) {
                let prefixLen = lower.distance(from: lower.startIndex, to: range.lowerBound)
                if let prefixEnd = trimmed.index(trimmed.startIndex, offsetBy: prefixLen, limitedBy: trimmed.endIndex) {
                    let prefix = String(trimmed[..<prefixEnd])
                        .trimmingCharacters(in: trailingClauseBoundaryTrimSet)
                    let words = prefix.split(whereSeparator: \.isWhitespace)
                    if words.count >= 2 {
                        return prefix
                    }
                }
            }
        }

        return nil
    }

    /// Classifies whether `text` carries no brake, a pure stop/cancel (`BRAKE_ONLY`), or a compound
    /// stop + replacement instruction (`BRAKE_AND_STEER`, e.g. `"别发，改成明天下午再发"`).
    ///
    /// Strictly distinguishes standalone/clause-level cancellation directives from object noun phrases
    /// containing `"取消"` / `"cancel"` (e.g. `"打开 Teams 然后搜索取消订单流程"` -> `.none`).
    public static func classifyBrakeIntent(_ text: String) -> JevBrakeIntent {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .none }

        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return .brakeOnly(reason: "active_turn_brake")
        }

        // 1. Check leading brake/cancel prefix followed by a substantive replacement clause (`BRAKE_AND_STEER`).
        if let leading = extractLeadingBrakePrefix(from: trimmed) {
            let remainder = leading.remainder.trimmingCharacters(in: trailingClauseBoundaryTrimSet)
            if remainder.isEmpty {
                return .brakeOnly(reason: "negation_detected")
            }
            let remSegments = ActiveTurnBargeInGuard.normalizedSegments(from: remainder)
            if ActiveTurnBargeInGuard.isStandaloneBrake(remSegments) || isPureDirectiveCancelClause(remainder) || isPureFiller(remainder) {
                return .brakeOnly(reason: "negation_detected")
            }
            // If the leading verb was an object-taking word like "取消订单流程" / "cancel my meeting"
            // without any pause/separator or action redirection, treat it as a normal user task, NOT a brake.
            if leading.requiresSeparatorForCompound && !leading.hadExplicitSeparator {
                return .none
            }
            return .brakeAndSteer(reason: "compound_brake_and_steer", correctionText: remainder)
        }

        // 2. Check unambiguous inline directive negations (never valid inside normal object noun phrases).
        let compactZH = segments.joined()
        let strongDirectiveNegationsZH = [
            "算了", "算了吧", "别开", "别打开", "别启动", "不要开", "不要打开", "不要启动",
            "不用开", "不用打开", "不用了", "别发", "不要发", "别点", "不要点", "别删", "不要删"
        ]
        for marker in strongDirectiveNegationsZH where compactZH.contains(marker) {
            return .brakeOnly(reason: "negation_detected")
        }

        let joinedWords = " " + segments.joined(separator: " ") + " "
        let strongDirectiveNegationsEN = [
            " never mind ", " nevermind ", " forget it ", " scratch that ",
            " cancel that ", " cancel it ", " abort that ", " abort it ",
            " dont open ", " do not open ", " dont launch ", " do not launch ",
            " dont start ", " do not start ", " dont send ", " do not send ",
            " stop opening ", " stop launching "
        ]
        for phrase in strongDirectiveNegationsEN where joinedWords.contains(phrase) {
            return .brakeOnly(reason: "negation_detected")
        }

        // 3. Clause-level check for ambiguous cancel tokens ("取消", "停止", "停下", "不要", "cancel", "abort", "stop").
        // Only treat them as cancellation directives when they stand as a directive clause (NOT embedded in
        // an object noun phrase such as "搜索取消订单流程" or "search how to cancel subscription").
        for clause in splitIntoClauses(trimmed) {
            if isPureDirectiveCancelClause(clause) {
                return .brakeOnly(reason: "negation_detected")
            }
        }

        return .none
    }

    /// Returns `true` when `text` contains a directive cancellation or negation (Guardrail #4 & Phase 0B contradiction check).
    /// Object noun phrases such as `"打开 Teams 然后搜索取消订单流程"` return `false`.
    public static func containsNegationOrCancel(_ text: String) -> Bool {
        classifyBrakeIntent(text) != .none
    }

    private struct LeadingBrakeMatch {
        let remainder: String
        let hadExplicitSeparator: Bool
        let requiresSeparatorForCompound: Bool
    }

    private static func extractLeadingBrakePrefix(from text: String) -> LeadingBrakeMatch? {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Strip leading polite / sequencing lead-ins ("请", "麻烦", "先", "please") so compound
        // directives like "请别发，改成明天下午再发" classify as `.brakeAndSteer` instead of `.brakeOnly`.
        trimmed = stripLeadingPolitePrefix(from: trimmed)
        guard !trimmed.isEmpty else { return nil }

        // Exclude pacing directives like "不要太快" / "不要太慢" from brake matching.
        let compactStart = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed).joined()
        if compactStart.hasPrefix("不要太快") || compactStart.hasPrefix("不要太慢") || compactStart.hasPrefix("不要这么快") {
            return nil
        }

        // Chinese leading brake prefixes (longest first).
        let cnPrefixes: [(prefix: String, requiresSeparator: Bool)] = [
            ("别发送了", false), ("不要发送了", false), ("别发送", false), ("不要发送", false),
            ("别发了", false), ("不要发了", false), ("别发", false), ("不要发", false),
            ("别点了", false), ("不要点了", false), ("别点", false), ("不要点", false),
            ("别打开", false), ("不要打开", false), ("别开了", false), ("不要开了", false), ("别开", false), ("不要开", false),
            ("停一下", false), ("停下", false), ("算了吧", false), ("算了", false),
            ("不对", true), ("错了", true), ("不是", true), ("不要了", false), ("不用了", false),
            ("取消吧", false), ("取消", true), ("停止", true), ("停", true), ("不要", true),
        ]
        for entry in cnPrefixes where trimmed.hasPrefix(entry.prefix) {
            let rawAfter = String(trimmed.dropFirst(entry.prefix.count))
            let hadSep = rawAfter.first.map { separatorLeadSet.contains($0.unicodeScalars.first!) } ?? false
            let cleanedAfter = rawAfter.trimmingCharacters(in: separatorLeadSet)
            return LeadingBrakeMatch(
                remainder: cleanedAfter,
                hadExplicitSeparator: hadSep,
                requiresSeparatorForCompound: entry.requiresSeparator
            )
        }

        // English leading brake prefixes (word-boundary matched).
        let lower = trimmed.lowercased()
        let enPrefixes: [(prefix: String, requiresSeparator: Bool)] = [
            ("cancel that", false), ("cancel it", false),
            ("never mind", false), ("nevermind", false), ("forget it", false), ("scratch that", false),
            ("don't send", false), ("dont send", false), ("do not send", false),
            ("don't open", false), ("dont open", false), ("do not open", false),
            ("don't click", false), ("dont click", false), ("do not click", false),
            ("stop it", false), ("stop now", false),
            ("abort", true), ("cancel", true), ("stop", true), ("wait", true), ("nope", true), ("no", true),
        ]
        for entry in enPrefixes where lower.hasPrefix(entry.prefix) {
            guard let endIdx = trimmed.index(trimmed.startIndex, offsetBy: entry.prefix.count, limitedBy: trimmed.endIndex) else {
                continue
            }
            if endIdx < trimmed.endIndex {
                let nextScalar = trimmed[endIdx...].unicodeScalars.first!
                if CharacterSet.alphanumerics.contains(nextScalar) {
                    continue
                }
            }
            let rawAfter = String(trimmed[endIdx...])
            let hadPunctSep = rawAfter.unicodeScalars.first.map {
                CharacterSet(charactersIn: ",.;:!?，。；：！？—-").contains($0)
            } ?? false
            let cleanedAfter = rawAfter.trimmingCharacters(in: separatorLeadSet)
            return LeadingBrakeMatch(
                remainder: cleanedAfter,
                hadExplicitSeparator: hadPunctSep,
                requiresSeparatorForCompound: entry.requiresSeparator
            )
        }
        return nil
    }

    private static let separatorLeadSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "，,。.;；:：!！?？、—-"))

    private static func stripLeadingPolitePrefix(from text: String) -> String {
        var current = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let cnPolite = ["麻烦你", "麻烦", "请先", "请", "先"]
        while !current.isEmpty {
            var stripped = false
            for prefix in cnPolite where current.hasPrefix(prefix) {
                current = String(current.dropFirst(prefix.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                stripped = true
                break
            }
            if !stripped {
                let lower = current.lowercased()
                if lower.hasPrefix("please") {
                    let endIdx = current.index(current.startIndex, offsetBy: 6)
                    if endIdx == current.endIndex || !CharacterSet.alphanumerics.contains(current[endIdx...].unicodeScalars.first!) {
                        current = String(current[endIdx...])
                            .trimmingCharacters(in: separatorLeadSet)
                        stripped = true
                    }
                }
            }
            if !stripped { break }
        }
        return current
    }

    private static func splitIntoClauses(_ text: String) -> [String] {
        let punctSet = CharacterSet(charactersIn: "，,。.;；!！?？\n")
        var clauses: [String] = []
        for piece in text.components(separatedBy: punctSet) {
            let trimmedPiece = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedPiece.isEmpty else { continue }
            clauses.append(trimmedPiece)
            // Also split on explicit mid-sentence connectors so trailing directive clauses like
            // "打开 Teams 然后取消吧" are inspected independently from "打开 Teams 然后搜索取消订单流程".
            for connector in ["然后", "还是", "干脆", " and then ", " then ", " and "] {
                if let range = trimmedPiece.range(of: connector, options: .caseInsensitive) {
                    let after = String(trimmedPiece[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !after.isEmpty {
                        clauses.append(after)
                    }
                }
            }
        }
        return clauses
    }

    private static func isPureDirectiveCancelClause(_ clause: String) -> Bool {
        let trimmed = clause.trimmingCharacters(in: trailingClauseBoundaryTrimSet)
        guard !trimmed.isEmpty else { return false }
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        guard !segments.isEmpty else { return false }
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return true
        }
        let compact = segments.joined()
        let directiveClausesZH: Set<String> = [
            "取消", "取消吧", "取消掉", "取消了", "先取消", "先取消吧", "还是取消", "还是取消吧",
            "算了", "算了吧", "不要", "不要了", "不用", "不用了", "停止", "停下", "停一下"
        ]
        if directiveClausesZH.contains(compact) {
            return true
        }
        let directiveClausesEN: Set<String> = [
            "cancel", "cancelit", "cancelthat", "abort", "stop", "stopit",
            "nevermind", "forgetit", "scratchthat"
        ]
        return directiveClausesEN.contains(compact)
    }

    /// Detects whether an active-turn steering fragment ends on a dangling connector or incomplete lead-in.
    public static func looksLikeIncompleteSteeringFragment(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if trimmed.hasSuffix("...") || trimmed.hasSuffix("…") {
            return true
        }

        // Never delay standalone directional or speed commands.
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        let compact = segments.joined()
        let immediateSingleCommands: Set<String> = [
            "上", "下", "左", "右", "往上", "往下", "往左", "往右", "向上", "向下", "向左", "向右",
            "快点", "慢点", "更快", "更慢", "换", "换个", "换一个",
            "up", "down", "left", "right", "faster", "slower"
        ]
        if immediateSingleCommands.contains(compact) {
            return false
        }

        let stripped = trimmed.trimmingCharacters(in: trailingClauseBoundaryTrimSet)
        guard !stripped.isEmpty else { return false }
        let lowerStripped = stripped.lowercased()

        // Chinese trailing connectors / incomplete lead-ins.
        let trailingConnectorsZH = [
            "然后再", "然后帮我", "然后把", "然后给", "然后",
            "并且", "而且", "顺便", "接着", "另外", "还有", "但是", "不过",
            "再帮我", "再把", "再给", "再",
            "请帮我", "帮我把", "帮我给", "帮我", "给我",
            "改一下", "改成", "换成", "发给", "如果", "把", "先", "给"
        ]
        for suffix in trailingConnectorsZH where stripped.hasSuffix(suffix) {
            return true
        }

        // Standalone lone Chinese action verb without object.
        let loneIncompleteVerbsZH: Set<String> = ["打开", "启动", "切到", "发", "发送", "查", "找", "搜", "写", "点"]
        if loneIncompleteVerbsZH.contains(stripped) {
            return true
        }

        // English trailing connectors / incomplete lead-ins (word-boundary matched).
        let enWords = lowerStripped
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
        guard !enWords.isEmpty else { return false }

        let trailingTwoWordConnectorsEN: [(String, String)] = [
            ("and", "then"), ("help", "me"), ("can", "you"), ("could", "you"),
            ("switch", "to"), ("change", "to"), ("send", "to"), ("move", "to"),
            ("give", "it"), ("tell", "him"), ("tell", "her")
        ]
        if enWords.count >= 2 {
            let lastTwo = (enWords[enWords.count - 2], enWords[enWords.count - 1])
            if trailingTwoWordConnectorsEN.contains(where: { $0 == lastTwo }) {
                return true
            }
        }

        let trailingSingleConnectorsEN: Set<String> = [
            "and", "then", "also", "but", "so", "or", "because", "if", "to", "for", "with"
        ]
        if let lastWord = enWords.last, trailingSingleConnectorsEN.contains(lastWord) {
            return true
        }

        // Single dangling English verb expecting an object.
        let loneIncompleteVerbsEN: Set<String> = [
            "open", "launch", "send", "check", "search", "click", "type", "message", "please"
        ]
        if enWords.count == 1, let only = enWords.first, loneIncompleteVerbsEN.contains(only) {
            return true
        }

        return false
    }

    // MARK: - Private Parsing Helpers

    private static let trailingClauseBoundaryTrimSet = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: "。.,，!！?？;；:：、…"))

    private static func isPureFiller(_ text: String) -> Bool {
        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: text)
        guard !segments.isEmpty else { return true }
        let guardPolicy = ActiveTurnBargeInGuard()
        if case .ignore(let reason) = guardPolicy.evaluate(segments: segments, peakRMS: nil, isBrake: false) {
            return reason == "filler_fragment" || reason == "empty_after_normalization"
        }
        return false
    }

    private static func startsWithSideEffectOrCommitVerb(_ text: String) -> Bool {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cnCommitPrefixes = [
            "发送", "发邮件", "发消息", "发短信", "发给", "删除", "删掉", "删了",
            "提交", "确认", "点击", "按下", "输入", "回复", "关闭", "退出", "卸载", "清空", "购买", "支付", "转账"
        ]
        for prefix in cnCommitPrefixes where lower.hasPrefix(prefix) {
            return true
        }
        let enCommitVerbs: Set<String> = [
            "send", "delete", "remove", "erase", "submit", "confirm", "click", "press",
            "type", "reply", "close", "quit", "kill", "uninstall", "pay", "buy", "transfer", "post"
        ]
        if let firstWord = lower.split(whereSeparator: { !$0.isLetter }).first,
           enCommitVerbs.contains(String(firstWord)) {
            return true
        }
        return false
    }

    private struct OpenVerbMatch {
        let verbText: String
        let separator: String
        let remainder: String
    }

    private static func stripLeadingOpenVerb(from text: String) -> OpenVerbMatch? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        // Chinese open/launch/switch prefixes (longest first).
        let cnVerbs = [
            "帮我打开", "请帮我打开", "给我打开", "先帮我打开", "请打开", "先打开",
            "帮我启动", "先启动", "帮我切换到", "帮我切到", "先切到",
            "切换到", "打开", "开启", "启动", "切到", "切回", "回到", "进入"
        ]
        for verb in cnVerbs where trimmed.hasPrefix(verb) {
            let after = String(trimmed.dropFirst(verb.count))
            let hasLeadingSpace = after.first?.isWhitespace == true
            return OpenVerbMatch(
                verbText: verb,
                separator: hasLeadingSpace ? " " : "",
                remainder: after.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }

        // English open/launch/switch prefixes (longest first, word-boundary enforced).
        let lower = trimmed.lowercased()
        let enVerbs = [
            "could you open", "can you open", "help me open", "please open", "first open",
            "switch to", "bring up", "go to",
            "open", "launch", "start", "focus"
        ]
        for verb in enVerbs where lower.hasPrefix(verb) {
            guard let endIdx = trimmed.index(trimmed.startIndex, offsetBy: verb.count, limitedBy: trimmed.endIndex) else {
                continue
            }
            if endIdx < trimmed.endIndex {
                let nextChar = trimmed[endIdx]
                guard nextChar.isWhitespace else { continue }
            }
            let verbOriginal = String(trimmed[..<endIdx])
            let remainder = String(trimmed[endIdx...]).trimmingCharacters(in: .whitespacesAndNewlines)
            return OpenVerbMatch(verbText: verbOriginal, separator: " ", remainder: remainder)
        }

        return nil
    }

    private struct TrailingBoundaryInfo {
        let hasExplicitConnector: Bool
        let trailingTokenCount: Int
        var hasBoundary: Bool {
            hasExplicitConnector || trailingTokenCount >= 2
        }
    }

    private static func inspectTrailingBoundary(_ rawRemainder: String) -> TrailingBoundaryInfo {
        var cleaned = rawRemainder.trimmingCharacters(
            in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。.;；:：、!！?？"))
        )
        guard !cleaned.isEmpty else {
            return TrailingBoundaryInfo(hasExplicitConnector: false, trailingTokenCount: 0)
        }

        // Strip trailing polite particles on single-clause commands ("打开 Chrome 吧", "open Chrome please").
        let politeEndings: Set<String> = ["一下吧", "一下", "吧", "啊", "呀", "呢", "哦", "please", "now", "for me"]
        let lowerCleaned = cleaned.lowercased()
        if politeEndings.contains(lowerCleaned) {
            return TrailingBoundaryInfo(hasExplicitConnector: false, trailingTokenCount: 0)
        }

        // Check explicit clause connectors at the start of the trailing remainder.
        let cnConnectors = [
            "然后", "并且", "顺便", "接着", "帮我", "再", "并", "给", "把", "查", "看", "发", "说", "写", "找", "搜"
        ]
        var hasExplicitConnector = false
        for connector in cnConnectors where cleaned.hasPrefix(connector) {
            hasExplicitConnector = true
            break
        }

        if !hasExplicitConnector {
            let enConnectors = [
                "and", "then", "to", "send", "check", "search", "message", "tell", "ask", "write", "find", "look"
            ]
            let firstWord = lowerCleaned
                .split(whereSeparator: { !$0.isLetter && !$0.isNumber })
                .first
                .map(String.init)
            if let firstWord, enConnectors.contains(firstWord) {
                hasExplicitConnector = true
            }
        }

        // Strip trailing polite suffix before counting substantive tokens.
        for polite in ["一下", "吧", "啊", "呀", "呢"] where cleaned.hasSuffix(polite) {
            cleaned = String(cleaned.dropLast(polite.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let tokenCount = countSubstantiveTokens(in: cleaned)
        return TrailingBoundaryInfo(
            hasExplicitConnector: hasExplicitConnector,
            trailingTokenCount: tokenCount
        )
    }

    private static func countSubstantiveTokens(in text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var cjkCharCount = 0
        var asciiWordBuffer = ""
        var wordTokens = 0

        for scalar in text.unicodeScalars {
            if isCJKScalar(scalar) {
                if !asciiWordBuffer.isEmpty {
                    wordTokens += 1
                    asciiWordBuffer = ""
                }
                cjkCharCount += 1
            } else if CharacterSet.alphanumerics.contains(scalar) {
                asciiWordBuffer.unicodeScalars.append(scalar)
            } else if !asciiWordBuffer.isEmpty {
                wordTokens += 1
                asciiWordBuffer = ""
            }
        }
        if !asciiWordBuffer.isEmpty {
            wordTokens += 1
        }
        // Treat every 2 CJK ideographs as ~1 substantive word token (e.g. "给玉林发" = 2 tokens).
        let cjkTokens = cjkCharCount / 2
        return wordTokens + cjkTokens
    }

    private static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3400...0x4DBF,
             0x4E00...0x9FFF,
             0xF900...0xFAFF,
             0x20000...0x2FA1F:
            return true
        default:
            return false
        }
    }
}
