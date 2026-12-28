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
        AliasRule(
            alias: "microsoft teams classic",
            canonicalNames: ["Microsoft Teams", "Microsoft Teams classic", "Microsoft Teams (work or school)"],
            bundleIDs: ["com.microsoft.teams2", "com.microsoft.teams"]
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
            alias: "邮件",
            canonicalNames: ["Mail"],
            bundleIDs: ["com.apple.mail"]
        ),
        AliasRule(
            alias: "邮箱",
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

    public static let live = LocalInstalledAppCatalog(lazyLoader: { discoverInstalledMacApps() })

    private let lock = NSLock()
    private let lazyLoader: (@Sendable () -> [InstalledAppRecord])?
    private var cachedInstalledApps: [InstalledAppRecord]?
    private var cachedSortedEntries: [ResolvedAliasEntry]?

    public var installedApps: [InstalledAppRecord] {
        ensureLoaded().apps
    }

    public init(installedApps: [InstalledAppRecord]) {
        self.lazyLoader = nil
        self.cachedInstalledApps = installedApps
        self.cachedSortedEntries = Self.buildAliasIndex(from: installedApps)
    }

    private init(lazyLoader: @escaping @Sendable () -> [InstalledAppRecord]) {
        self.lazyLoader = lazyLoader
        self.cachedInstalledApps = nil
        self.cachedSortedEntries = nil
    }

    private func ensureLoaded() -> (apps: [InstalledAppRecord], entries: [ResolvedAliasEntry]) {
        lock.withLock {
            if let apps = cachedInstalledApps, let entries = cachedSortedEntries {
                return (apps, entries)
            }
            let discovered = lazyLoader?() ?? []
            let entries = Self.buildAliasIndex(from: discovered)
            cachedInstalledApps = discovered
            cachedSortedEntries = entries
            return (discovered, entries)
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

    /// Resolves an exact alias or installed app name strictly against installed `.app` bundles.
    public func resolve(appName raw: String) -> LocalPrepAppTarget? {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return nil }
        let entries = ensureLoaded().entries
        guard let entry = entries.first(where: { $0.alias == key }) else {
            return nil
        }
        return LocalPrepAppTarget(
            canonicalName: entry.record.canonicalName,
            bundleID: entry.record.bundleID,
            appURL: entry.record.appURL,
            matchedAlias: entry.alias
        )
    }

    /// Matches the longest verified installed app name at the start of `text`, respecting Latin word boundaries
    /// while permitting space-free CJK transitions (e.g. `"Teams然后给Yulin发消息"`).
    public func matchLeadingApp(
        in text: String
    ) -> (target: LocalPrepAppTarget, matchedText: String, trailingRemainder: String)? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lower = trimmed.lowercased()
        let entries = ensureLoaded().entries

        for entry in entries {
            guard lower.hasPrefix(entry.alias) else { continue }
            guard let endIdx = trimmed.index(
                trimmed.startIndex,
                offsetBy: entry.alias.count,
                limitedBy: trimmed.endIndex
            ) else {
                continue
            }

            // Enforce ASCII alphanumeric boundary so "code" never matches "codec" and "teams" never matches "teamspeak".
            if let lastMatchedScalar = entry.alias.unicodeScalars.last,
               Self.isASCIIWordScalar(lastMatchedScalar),
               endIdx < trimmed.endIndex,
               let nextScalar = trimmed[endIdx...].unicodeScalars.first,
               Self.isASCIIWordScalar(nextScalar) {
                continue
            }

            let matched = String(trimmed[..<endIdx])
            let remainder = String(trimmed[endIdx...])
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
}

// MARK: - Jev Decision & Optional On-Device SLM Contract

/// Decision emitted by the async sidecar `JevClauseDispatcher`.
public enum JevDecision: Sendable, Equatable {
    case hold(reason: String)
    case dispatchPrep(appTarget: LocalPrepAppTarget, clauseText: String, confidence: Double)
    case dispatchFull
    case steerCoalesce(bufferedText: String, shouldFlush: Bool)
    case brake(reason: String)
    case ignore(reason: String)

    public var telemetryKind: String {
        switch self {
        case .hold: return "hold"
        case .dispatchPrep: return "dispatch_prep"
        case .dispatchFull: return "dispatch_full"
        case .steerCoalesce: return "steer_coalesce"
        case .brake: return "brake"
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

    private let lock = NSLock()
    public let catalog: LocalInstalledAppCatalog
    public let minStableFrames: Int
    public let minStabilitySpanMs: Double
    public let slmEnabled: Bool
    public let slmTimeoutMs: Double
    public let steerCoalesceWindowMs: Double
    private let semanticScorer: (any JevSemanticScorer)?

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
        self.minStableFrames = max(2, minStableFrames)
        self.minStabilitySpanMs = max(0.0, minStabilitySpanMs)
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
            return .ignore(reason: "empty")
        }

        // Guardrail #4 (Highest Priority): Negation / self-correction immediately brakes and suppresses prep.
        if Self.containsNegationOrCancel(trimmed) {
            lock.withLock {
                var state = utteranceStates[input.utteranceID] ?? UtteranceStabilityState()
                state.braked = true
                storeUtteranceStateLocked(state, for: input.utteranceID)
                if input.isActiveTurn {
                    steerCoalesce.clear()
                }
            }
            return .brake(reason: "negation_detected")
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
            return .dispatchFull
        }

        // Parse leading idempotent open/launch/focus verb.
        guard let openClause = Self.stripLeadingOpenVerb(from: trimmed) else {
            // Non-open utterance (e.g. Q&A, general task) -> passthrough without blocking.
            return .dispatchFull
        }

        let afterVerb = openClause.remainder.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !afterVerb.isEmpty else {
            return .hold(reason: "awaiting_app_name")
        }

        // Guardrail #2: Strict Local Entity Match against installed macOS `.app` bundles.
        guard let appMatch = catalog.matchLeadingApp(in: afterVerb) else {
            // Unresolved or garbled entity (e.g. "打开 tings 然后...") MUST be rejected with `.hold`.
            lock.withLock {
                var state = utteranceStates[input.utteranceID] ?? UtteranceStabilityState()
                state.clauseKey = nil
                state.firstSeenAt = nil
                state.consecutiveFrames = 0
                storeUtteranceStateLocked(state, for: input.utteranceID)
            }
            return .hold(reason: "unresolved_app_entity")
        }

        let clauseText = "\(openClause.verbText)\(openClause.separator)\(appMatch.matchedText)"
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let clauseKey = "open:\(appMatch.target.bundleID.lowercased())"

        // Track consecutive Clause-1 prefix stability across partial frames.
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

    /// Async sidecar evaluation supporting optional on-device `<80ms` SLM disambiguation when
    /// `slmEnabled == true` and deterministic evaluation lands on an ambiguous `.hold` or `.steerCoalesce`.
    /// Never overrides `.brake`, never invents `.dispatchPrep` for unverified apps, and always falls
    /// back immediately to the deterministic decision if SLM exceeds the timeout budget.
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
            candidateClause: Self.extractActionableClausePrefix(from: input.text)
        )

        let timeoutNs = UInt64(max(1.0, slmTimeoutMs) * 1_000_000.0)
        let slmDecision = await Self.runWithTimeout(timeoutNanoseconds: timeoutNs) {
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

    private static func runWithTimeout<T: Sendable>(
        timeoutNanoseconds: UInt64,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask {
                await operation()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    // MARK: - Phase 3: Active-Turn STEER_COALESCE

    /// Evaluates an admitted active-turn steering utterance.
    /// - Urgent brake/cancel phrases ALWAYS bypass coalesce immediately (`.brake`).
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

        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) || Self.containsNegationOrCancel(trimmed) {
            cancelPendingSteerCoalesce()
            return .brake(reason: "active_turn_brake")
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

    /// Returns `true` when `text` contains a cancellation or negation directive (Guardrail #4 & Phase 0B contradiction check).
    public static func containsNegationOrCancel(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let segments = ActiveTurnBargeInGuard.normalizedSegments(from: trimmed)
        if ActiveTurnBargeInGuard.isStandaloneBrake(segments) {
            return true
        }

        let compactZH = segments.joined()
        let cnNegations = [
            "算了", "算了吧", "别开", "别打开", "别启动", "不要开", "不要打开", "不要启动",
            "不用开", "不用打开", "不用了", "取消", "别发", "不要发", "别点", "不要点",
            "别删", "不要删", "停下", "停止"
        ]
        for marker in cnNegations where compactZH.contains(marker) {
            return true
        }
        // Handle "不要" when not part of pacing directives like "不要太快"/"不要太慢".
        if compactZH.contains("不要")
            && !compactZH.contains("不要太快")
            && !compactZH.contains("不要太慢")
            && !compactZH.contains("不要这么快") {
            return true
        }

        let words = segments
        let joinedWords = " " + words.joined(separator: " ") + " "
        let enNegationPhrases = [
            " cancel ", " never mind ", " nevermind ", " forget it ", " scratch that ", " abort ",
            " dont open ", " do not open ", " dont launch ", " do not launch ",
            " dont start ", " do not start ", " dont send ", " do not send ",
            " stop opening ", " stop launching "
        ]
        for phrase in enNegationPhrases where joinedWords.contains(phrase) {
            return true
        }
        return false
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
