import Carbon
import Foundation

/// `.env`-only A/B selector for the voice transcription & endpointing pipeline (`SKYDIVE_VOICE_PIPELINE`).
/// - `localVAD` (default, Route A): `azure-streaming-asr` + Silero VAD CoreML + Smart-Turn v3.2 EOU + 60s `.dormant`.
/// - `azureSemanticVAD` (Route B): `azure-speech-streaming` + `azure_semantic_vad` cloud EOU + Silero VAD CoreML `.dormant` (60s idle & zero-clipping wake-up).
public enum VoicePipelinePreset: String, CaseIterable, Sendable {
    case localVAD = "local_vad"
    case azureSemanticVAD = "azure_semantic_vad"

    public static func parse(_ raw: String?) -> VoicePipelinePreset {
        guard let raw else { return .localVAD }
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "azure_semantic_vad", "semantic_vad", "azure", "route_b", "b":
            return .azureSemanticVAD
        default:
            return .localVAD
        }
    }
}

/// Shared Layer-1 voice decision mode (`SKYDIVE_CLOUD_DECISION_MODE`).
/// - `off`: disabled completely (default for `cloud` without an explicit `SKYDIVE_DECISION_DEPLOYMENT`,
///   and fail-closed fallback for unrecognized values).
/// - `active`: evaluates partials and dispatches early planner turns on qualifying `cloud` or `local` scores
///   (default for `local` or a configured `cloud` deployment).
public enum CloudDecisionMode: String, CaseIterable, Sendable, Equatable {
    case off = "off"
    case active = "active"

    public static func parse(_ raw: String?, deploymentConfigured: Bool) -> CloudDecisionMode {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return deploymentConfigured ? .active : .off
        }
        switch raw {
        case "off", "0", "false", "no", "disabled", "none":
            return .off
        case "active", "1", "true", "yes", "on", "enabled":
            return .active
        default:
            return .off
        }
    }
}

/// Controls narration vs. executable desktop action ordering in the `.reply` system prompt
/// (`SKYDIVE_REPLY_ACTION_ORDER`).
/// - `actionBeforeReply` (default): emit executable desktop action lines first; optional brief narration after.
/// - `replyBeforeAction`: allow a single short progress narration line before the first command.
public enum ReplyActionOrder: String, CaseIterable, Sendable, Equatable {
    case actionBeforeReply = "action_before_reply"
    case replyBeforeAction = "reply_before_action"

    public static func parse(_ raw: String?) -> ReplyActionOrder {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return .actionBeforeReply
        }
        switch raw {
        case "reply_before_action", "reply-before-action", "reply_first", "reply-first", "reply":
            return .replyBeforeAction
        case "action_before_reply", "action-before-reply", "action_first", "action-first", "action":
            return .actionBeforeReply
        default:
            return .actionBeforeReply
        }
    }
}

/// Parsed macOS Carbon global hotkey specification (default `ctrl+opt+space` -> `⌃⌥Space`).
public struct VoiceHotkeySpec: Equatable, Sendable {
    public static let defaultRaw = "ctrl+opt+space"
    public static let defaultSpec = VoiceHotkeySpec(
        keyCode: UInt32(kVK_Space),
        carbonModifiers: UInt32(controlKey | optionKey),
        displayLabel: "⌃⌥Space",
        normalizedRaw: "ctrl+opt+space"
    )

    public let keyCode: UInt32
    public let carbonModifiers: UInt32
    public let displayLabel: String
    public let normalizedRaw: String

    public init(
        keyCode: UInt32,
        carbonModifiers: UInt32,
        displayLabel: String,
        normalizedRaw: String
    ) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
        self.displayLabel = displayLabel
        self.normalizedRaw = normalizedRaw
    }

    /// Parses a hotkey string such as `"opt+shift+space"`, `"Option + Shift + Space"`,
    /// `"ctrl+shift+space"`, `"ctrl+space"`, `"opt+space"`, or `"⌥⇧Space"`.
    /// Falls back safely to `defaultSpec` (`⌥⇧Space`) when empty or invalid.
    public static func parse(_ raw: String?) -> VoiceHotkeySpec {
        guard let raw else { return defaultSpec }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return defaultSpec }

        let expanded = trimmed
            .replacingOccurrences(of: "⌃", with: " ctrl ")
            .replacingOccurrences(of: "⌥", with: " opt ")
            .replacingOccurrences(of: "⇧", with: " shift ")
            .replacingOccurrences(of: "⌘", with: " cmd ")

        let rawTokens = expanded
            .lowercased()
            .components(separatedBy: CharacterSet(charactersIn: "+- \t"))
            .filter { !$0.isEmpty }

        guard !rawTokens.isEmpty else { return defaultSpec }

        var hasCtrl = false
        var hasOpt = false
        var hasShift = false
        var hasCmd = false
        var keySpec: (code: UInt32, display: String, raw: String)? = nil

        for token in rawTokens {
            switch token {
            case "ctrl", "control":
                hasCtrl = true
            case "opt", "option", "alt":
                hasOpt = true
            case "shift":
                hasShift = true
            case "cmd", "command", "meta", "super":
                hasCmd = true
            default:
                // Only one trigger key is permitted; reject ambiguous/unknown tokens.
                guard keySpec == nil, let mapped = mapKeyToken(token) else {
                    return defaultSpec
                }
                keySpec = mapped
            }
        }

        var modifiers: UInt32 = 0
        var displayPrefix = ""
        var rawParts: [String] = []
        if hasCtrl {
            modifiers |= UInt32(controlKey)
            displayPrefix += "⌃"
            rawParts.append("ctrl")
        }
        if hasOpt {
            modifiers |= UInt32(optionKey)
            displayPrefix += "⌥"
            rawParts.append("opt")
        }
        if hasShift {
            modifiers |= UInt32(shiftKey)
            displayPrefix += "⇧"
            rawParts.append("shift")
        }
        if hasCmd {
            modifiers |= UInt32(cmdKey)
            displayPrefix += "⌘"
            rawParts.append("cmd")
        }

        // Require at least one modifier and one valid trigger key so bare keys never hijack typing.
        guard modifiers != 0, let key = keySpec else {
            return defaultSpec
        }

        rawParts.append(key.raw)
        return VoiceHotkeySpec(
            keyCode: key.code,
            carbonModifiers: modifiers,
            displayLabel: displayPrefix + key.display,
            normalizedRaw: rawParts.joined(separator: "+")
        )
    }

    private static func mapKeyToken(_ token: String) -> (code: UInt32, display: String, raw: String)? {
        switch token {
        case "space", "spacebar":
            return (UInt32(kVK_Space), "Space", "space")
        case "return", "enter":
            return (UInt32(kVK_Return), "↩", "return")
        case "tab":
            return (UInt32(kVK_Tab), "⇥", "tab")
        case "f1": return (UInt32(kVK_F1), "F1", "f1")
        case "f2": return (UInt32(kVK_F2), "F2", "f2")
        case "f3": return (UInt32(kVK_F3), "F3", "f3")
        case "f4": return (UInt32(kVK_F4), "F4", "f4")
        case "f5": return (UInt32(kVK_F5), "F5", "f5")
        case "f6": return (UInt32(kVK_F6), "F6", "f6")
        case "f7": return (UInt32(kVK_F7), "F7", "f7")
        case "f8": return (UInt32(kVK_F8), "F8", "f8")
        case "f9": return (UInt32(kVK_F9), "F9", "f9")
        case "f10": return (UInt32(kVK_F10), "F10", "f10")
        case "f11": return (UInt32(kVK_F11), "F11", "f11")
        case "f12": return (UInt32(kVK_F12), "F12", "f12")
        case "a": return (UInt32(kVK_ANSI_A), "A", "a")
        case "b": return (UInt32(kVK_ANSI_B), "B", "b")
        case "c": return (UInt32(kVK_ANSI_C), "C", "c")
        case "d": return (UInt32(kVK_ANSI_D), "D", "d")
        case "e": return (UInt32(kVK_ANSI_E), "E", "e")
        case "f": return (UInt32(kVK_ANSI_F), "F", "f")
        case "g": return (UInt32(kVK_ANSI_G), "G", "g")
        case "h": return (UInt32(kVK_ANSI_H), "H", "h")
        case "i": return (UInt32(kVK_ANSI_I), "I", "i")
        case "j": return (UInt32(kVK_ANSI_J), "J", "j")
        case "k": return (UInt32(kVK_ANSI_K), "K", "k")
        case "l": return (UInt32(kVK_ANSI_L), "L", "l")
        case "m": return (UInt32(kVK_ANSI_M), "M", "m")
        case "n": return (UInt32(kVK_ANSI_N), "N", "n")
        case "o": return (UInt32(kVK_ANSI_O), "O", "o")
        case "p": return (UInt32(kVK_ANSI_P), "P", "p")
        case "q": return (UInt32(kVK_ANSI_Q), "Q", "q")
        case "r": return (UInt32(kVK_ANSI_R), "R", "r")
        case "s": return (UInt32(kVK_ANSI_S), "S", "s")
        case "t": return (UInt32(kVK_ANSI_T), "T", "t")
        case "u": return (UInt32(kVK_ANSI_U), "U", "u")
        case "v": return (UInt32(kVK_ANSI_V), "V", "v")
        case "w": return (UInt32(kVK_ANSI_W), "W", "w")
        case "x": return (UInt32(kVK_ANSI_X), "X", "x")
        case "y": return (UInt32(kVK_ANSI_Y), "Y", "y")
        case "z": return (UInt32(kVK_ANSI_Z), "Z", "z")
        case "0": return (UInt32(kVK_ANSI_0), "0", "0")
        case "1": return (UInt32(kVK_ANSI_1), "1", "1")
        case "2": return (UInt32(kVK_ANSI_2), "2", "2")
        case "3": return (UInt32(kVK_ANSI_3), "3", "3")
        case "4": return (UInt32(kVK_ANSI_4), "4", "4")
        case "5": return (UInt32(kVK_ANSI_5), "5", "5")
        case "6": return (UInt32(kVK_ANSI_6), "6", "6")
        case "7": return (UInt32(kVK_ANSI_7), "7", "7")
        case "8": return (UInt32(kVK_ANSI_8), "8", "8")
        case "9": return (UInt32(kVK_ANSI_9), "9", "9")
        default:
            return nil
        }
    }
}

/// Loads runtime configuration using a deterministic 3-tier model:
/// 1. `ProcessInfo.processInfo.environment` (explicit per-launch CLI/CI overrides)
/// 2. User runtime `.env`: `SKYDIVE_ENV_FILE` when set (non-empty) in process env, otherwise
///    `~/Library/Application Support/CopilotSkydive/.env`
/// 3. Optional bundled non-secret defaults: `Bundle.main.resourceURL/.env` (lowest-priority fallback)
public struct EnvConfig: Sendable {
    public struct OverrideConflict: Sendable, Equatable {
        public let key: String
        public let winningSource: String
        public let overriddenSources: [String]

        public init(key: String, winningSource: String, overriddenSources: [String]) {
            self.key = key
            self.winningSource = winningSource
            self.overriddenSources = overriddenSources
        }
    }

    public static let shared: EnvConfig = EnvConfig.load()

    /// Paired endpoint -> API key mappings guarded against cross-source credential splicing.
    /// If a higher-priority layer overrides an endpoint without also supplying its matching API key,
    /// any inherited lower-priority API key is cleared rather than spliced onto the new resource.
    private static let endpointToApiKeyPairs: [(endpointKey: String, apiKey: String)] = [
        ("AZURE_OPENAI_ENDPOINT", "AZURE_OPENAI_API_KEY"),
        ("AZURE_OPENAI_BASE_URL", "AZURE_OPENAI_API_KEY"),
        ("SKYDIVE_RESPONSES_ENDPOINT", "AZURE_OPENAI_API_KEY"),
        ("SKYDIVE_DECISION_ENDPOINT", "SKYDIVE_DECISION_API_KEY"),
    ]

    public let values: [String: String]
    /// Non-secret key provenance mapping each present key to a redacted source label
    /// (`process_env`, `explicit_env_file`, `app_support_dotenv`, `custom_dotenv_N`).
    public let sources: [String: String]
    /// Keys defined in a `.env` file that were overridden by a higher-priority `.env` file or `process_env`
    /// (key names and redacted source labels only — never secret values or filesystem paths).
    public let overrideConflicts: [OverrideConflict]
    /// Sorted list of inherited lower-priority API key names cleared because a higher-priority source
    /// overrode the paired endpoint without supplying a matching API key (key names only — never values).
    public let clearedInheritedKeys: [String]

    public init(
        values: [String: String],
        sources: [String: String] = [:],
        overrideConflicts: [OverrideConflict] = [],
        clearedInheritedKeys: [String] = []
    ) {
        self.values = values
        self.sources = sources
        self.overrideConflicts = overrideConflicts
        self.clearedInheritedKeys = clearedInheritedKeys
    }

    /// Returns the redacted source label for `key`, or `nil` when the key is unset/empty.
    public func source(forKey key: String) -> String? {
        guard self[key] != nil else { return nil }
        return sources[key] ?? "in_memory"
    }

    /// Redacted host-only representation of the resolved primary Responses endpoint
    /// (strips scheme, path, query, and any accidental userinfo/keys).
    public var resolvedEndpointHost: String? {
        if let url = try? ResponsesClient.resolveEndpointURL(config: self),
           let host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines),
           !host.isEmpty {
            return host
        }
        return nil
    }

    /// Redacted provenance label for the key that determined `resolvedEndpointHost`.
    public var resolvedEndpointSource: String? {
        if let rawAzure = azureEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines), !rawAzure.isEmpty {
            return source(forKey: "AZURE_OPENAI_ENDPOINT")
        }
        if openAIApiKey != nil {
            return source(forKey: "OPENAI_API_KEY")
        }
        return nil
    }

    public static func load(searchPaths: [URL] = defaultEnvPaths()) -> EnvConfig {
        load(searchPaths: searchPaths, environment: ProcessInfo.processInfo.environment)
    }

    public static func load(
        searchPaths: [URL]? = nil,
        environment: [String: String]
    ) -> EnvConfig {
        let resolvedPaths = searchPaths ?? defaultEnvPaths(environment: environment)
        let labeledPaths = labelSearchPaths(resolvedPaths, environment: environment)

        var merged: [String: String] = [:]
        var keySources: [String: String] = [:]
        // Track all `.env` source labels that defined a non-empty value for each key (lowest -> highest).
        var dotEnvDefiningSources: [String: [String]] = [:]
        var clearedKeySet: Set<String> = []

        func clearInheritedApiKeyIfNeeded(_ apiKeyName: String, layerValues: [String: String], label: String) {
            let layerKeyVal = layerValues[apiKeyName]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if layerKeyVal.isEmpty,
               let existingKey = merged[apiKeyName],
               !existingKey.isEmpty,
               keySources[apiKeyName] != label {
                merged.removeValue(forKey: apiKeyName)
                keySources.removeValue(forKey: apiKeyName)
                clearedKeySet.insert(apiKeyName)
            }
        }

        func applyLayer(_ layerValues: [String: String], label: String, isDotEnv: Bool) {
            // Only clear an inherited lower-priority API key when a higher-priority layer sets a
            // normalized endpoint that actually differs from the inherited endpoint for that pair.
            var mainEndpointChanged = false
            for pair in endpointToApiKeyPairs {
                guard let epVal = layerValues[pair.endpointKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !epVal.isEmpty else {
                    continue
                }
                let newNorm = Self.normalizedEndpointComparisonKey(epVal)
                let siblingEndpointKeys: [String] = (pair.apiKey == "AZURE_OPENAI_API_KEY")
                    ? ["AZURE_OPENAI_ENDPOINT", "AZURE_OPENAI_BASE_URL", "SKYDIVE_RESPONSES_ENDPOINT"]
                    : [pair.endpointKey]
                let existingEp = merged[pair.endpointKey]?.trimmingCharacters(in: .whitespacesAndNewlines)
                    ?? siblingEndpointKeys.compactMap {
                        let v = merged[$0]?.trimmingCharacters(in: .whitespacesAndNewlines)
                        return (v?.isEmpty == false) ? v : nil
                    }.first
                guard let existingEp, !existingEp.isEmpty else { continue }
                let oldNorm = Self.normalizedEndpointComparisonKey(existingEp)
                if newNorm != oldNorm {
                    clearInheritedApiKeyIfNeeded(pair.apiKey, layerValues: layerValues, label: label)
                    if pair.endpointKey == "AZURE_OPENAI_ENDPOINT" || pair.endpointKey == "SKYDIVE_RESPONSES_ENDPOINT" {
                        mainEndpointChanged = true
                    }
                }
            }

            // When the primary Azure endpoint changes and no explicit SKYDIVE_DECISION_ENDPOINT is pinned,
            // the derived decision endpoint also moved to the new resource — clear any inherited decision key.
            if mainEndpointChanged {
                let layerDecisionEP = layerValues["SKYDIVE_DECISION_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let existingDecisionEP = merged["SKYDIVE_DECISION_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if layerDecisionEP.isEmpty && existingDecisionEP.isEmpty {
                    clearInheritedApiKeyIfNeeded("SKYDIVE_DECISION_API_KEY", layerValues: layerValues, label: label)
                }
            }

            for (k, v) in layerValues {
                merged[k] = v
                if v.isEmpty {
                    keySources.removeValue(forKey: k)
                } else {
                    keySources[k] = label
                    clearedKeySet.remove(k)
                    if isDotEnv {
                        dotEnvDefiningSources[k, default: []].append(label)
                    }
                }
            }
        }

        // Lower-priority files first so higher-priority files and process env win.
        for entry in labeledPaths.reversed() {
            if let text = try? String(contentsOf: entry.url, encoding: .utf8) {
                applyLayer(parseDotEnv(text), label: entry.label, isDotEnv: true)
            }
        }
        applyLayer(environment, label: "process_env", isDotEnv: false)

        // Build non-secret conflict records for any key defined in a `.env` file that was shadowed
        // by either a higher-priority `.env` file or `process_env`.
        var conflicts: [OverrideConflict] = []
        for (key, dotEnvSourcesAscending) in dotEnvDefiningSources {
            guard let winner = keySources[key] else { continue }
            var overridden: [String] = []
            if winner == "process_env" {
                overridden = dotEnvSourcesAscending.reversed()
            } else if dotEnvSourcesAscending.count > 1 {
                // Highest-priority `.env` is last in ascending order; all earlier ones were overridden.
                overridden = Array(dotEnvSourcesAscending.dropLast().reversed())
            }
            if !overridden.isEmpty {
                conflicts.append(OverrideConflict(
                    key: key,
                    winningSource: winner,
                    overriddenSources: overridden
                ))
            }
        }
        conflicts.sort { $0.key < $1.key }

        return EnvConfig(
            values: merged,
            sources: keySources,
            overrideConflicts: conflicts,
            clearedInheritedKeys: clearedKeySet.sorted()
        )
    }

    /// Canonical comparison key for Azure / OpenAI endpoints so cosmetic differences (trailing slash,
    /// letter case, `.cognitiveservices.azure.com` vs `.openai.azure.com` / `.services.ai.azure.com` on
    /// the same resource) compare equal while distinct hosts/resources compare unequal.
    internal static func normalizedEndpointComparisonKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let withScheme = trimmed.contains("://") ? trimmed : "https://\(trimmed)"
        guard let comps = URLComponents(string: withScheme),
              let rawHost = comps.host?.lowercased(),
              !rawHost.isEmpty else {
            return trimmed.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let scheme = (comps.scheme ?? "https").lowercased()
        let azureSuffixes = [
            ".cognitiveservices.azure.com",
            ".services.ai.azure.com",
            ".openai.azure.com",
        ]
        var normalizedHost = rawHost
        for suffix in azureSuffixes where rawHost.hasSuffix(suffix) {
            let prefix = String(rawHost.dropLast(suffix.count))
            if !prefix.isEmpty && !prefix.hasSuffix(".") {
                normalizedHost = "\(prefix).openai.azure.com"
            }
            break
        }
        var path = comps.path
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/" { path = "" }
        let portPart = comps.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(normalizedHost)\(portPart)\(path.lowercased())"
    }

    public static func defaultEnvPaths(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [URL] {
        var paths: [URL] = []
        if let explicitPath = explicitEnvFileURL(from: environment) {
            paths.append(explicitPath)
        } else if let appSupport = appSupportEnvFileURL() {
            paths.append(appSupport)
        }
        if let bundleRes = bundleResourcesEnvFileURL() {
            paths.append(bundleRes)
        }
        return paths
    }

    private static func explicitEnvFileURL(from environment: [String: String]) -> URL? {
        guard let raw = environment["SKYDIVE_ENV_FILE"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        let expanded = (raw as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded)
    }

    private static func appSupportEnvFileURL() -> URL? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("CopilotSkydive/.env")
    }

    private static func bundleResourcesEnvFileURL() -> URL? {
        Bundle.main.resourceURL?.appendingPathComponent(".env")
    }

    private static func labelSearchPaths(
        _ paths: [URL],
        environment: [String: String]
    ) -> [(url: URL, label: String)] {
        let explicitStandardized = explicitEnvFileURL(from: environment)?.standardizedFileURL.path
        let appSupportStandardized = appSupportEnvFileURL()?.standardizedFileURL.path
        let bundleResStandardized = bundleResourcesEnvFileURL()?.standardizedFileURL.path

        var seenPaths: Set<String> = []
        var result: [(url: URL, label: String)] = []
        var customIndex = 0
        for url in paths {
            let stdPath = url.standardizedFileURL.path
            guard seenPaths.insert(stdPath).inserted else { continue }
            let label: String
            if let explicitStandardized, stdPath == explicitStandardized {
                label = "explicit_env_file"
            } else if let appSupportStandardized, stdPath == appSupportStandardized {
                label = "app_support_dotenv"
            } else if let bundleResStandardized, stdPath == bundleResStandardized {
                label = "bundle_resources_dotenv"
            } else {
                label = "custom_dotenv_\(customIndex)"
                customIndex += 1
            }
            result.append((url: url, label: label))
        }
        return result
    }

    public static func parseDotEnv(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let cleanLine = line.hasPrefix("export ") ? String(line.dropFirst(7)) : line
            guard let eq = cleanLine.firstIndex(of: "=") else { continue }
            let key = String(cleanLine[..<eq]).trimmingCharacters(in: .whitespaces)
            let rawVal = String(cleanLine[cleanLine.index(after: eq)...])
            let val = parseDotEnvValue(rawVal)
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
    }

    /// Parses a single `.env` value following standard dotenv rules:
    /// - Quoted values (`"..."` / `'...'`) preserve internal `#` characters and ignore trailing `# ...` comments after the closing quote.
    /// - Unquoted values strip inline comments starting at `#` when preceded by whitespace (` ` / `\t`), while keeping `#` inside tokens (e.g. URL fragments or hex colors like `COLOR=#00ff00`).
    private static func parseDotEnvValue(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return "" }

        if first == "\"" || first == "'" {
            let quote = first
            var out = ""
            var idx = trimmed.index(after: trimmed.startIndex)
            var closed = false
            while idx < trimmed.endIndex {
                let ch = trimmed[idx]
                if quote == "\"" && ch == "\\" {
                    let next = trimmed.index(after: idx)
                    if next < trimmed.endIndex {
                        let esc = trimmed[next]
                        switch esc {
                        case "\"": out.append("\"")
                        case "\\": out.append("\\")
                        case "n": out.append("\n")
                        case "t": out.append("\t")
                        case "r": out.append("\r")
                        default:
                            out.append("\\")
                            out.append(esc)
                        }
                        idx = trimmed.index(after: next)
                        continue
                    }
                }
                if ch == quote {
                    closed = true
                    break
                }
                out.append(ch)
                idx = trimmed.index(after: idx)
            }
            if closed {
                return out
            }
            return trimmed
        }

        // Unquoted value: if the trimmed value starts with `#` alone or `# ` / `#\t`, treat it
        // as an empty value with a comment (while preserving hex colors like `COLOR=#00ff00`).
        if trimmed == "#" || trimmed.hasPrefix("# ") || trimmed.hasPrefix("#\t") {
            return ""
        }

        // Scan `raw` (preserving leading whitespace after `=`) so `KEY= # comment` strips
        // the comment while `COLOR=#00ff00` and URL `#fragment` stay intact.
        var idx = raw.startIndex
        var prevWasWhitespace = false
        while idx < raw.endIndex {
            let ch = raw[idx]
            if ch == "#" && prevWasWhitespace {
                return String(raw[..<idx]).trimmingCharacters(in: .whitespaces)
            }
            prevWasWhitespace = (ch == " " || ch == "\t")
            idx = raw.index(after: idx)
        }
        return trimmed
    }

    public subscript(_ key: String) -> String? {
        guard let v = values[key], !v.isEmpty else { return nil }
        return v
    }

    public func bool(_ key: String, default fallback: Bool) -> Bool {
        guard let raw = self[key]?.lowercased() else { return fallback }
        return raw == "1" || raw == "true" || raw == "yes"
    }

    public func int(_ key: String, default fallback: Int) -> Int {
        guard let raw = self[key], let v = Int(raw) else { return fallback }
        return v
    }

    public func double(_ key: String, default fallback: Double) -> Double {
        guard let raw = self[key], let v = Double(raw) else { return fallback }
        return v
    }

    // Typed convenience accessors
    public var azureEndpoint: String? { self["AZURE_OPENAI_ENDPOINT"] }
    public var azureApiKey: String? { self["AZURE_OPENAI_API_KEY"] }
    public var openAIApiKey: String? { self["OPENAI_API_KEY"] }
    public var backend: String { "responses-direct" }
    public var responsesModel: String {
        if let raw = self["SKYDIVE_RESPONSES_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        return "gpt-4.1"
    }
    public static func parseResponsesReasoningEffort(_ raw: String?) -> ResponsesReasoningEffort {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return .none
        }
        switch raw {
        case "minimal", "none":
            // Live Azure /openai/v1/responses rejects "minimal" with HTTP 400; sanitize safely to "none".
            return .none
        case "low":
            return .low
        case "medium":
            return .medium
        case "high":
            return .high
        default:
            return .none
        }
    }
    public var responsesReasoningEffort: ResponsesReasoningEffort {
        Self.parseResponsesReasoningEffort(self["SKYDIVE_RESPONSES_REASONING_EFFORT"])
    }
    /// Maximum output tokens per Responses response (`SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS`, default `1024`, clamped to `16...16_384`).
    public var responsesMaxOutputTokens: Int {
        guard let raw = self["SKYDIVE_RESPONSES_MAX_OUTPUT_TOKENS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              let limit = Int(raw), limit > 0 else {
            return 1024
        }
        return min(16_384, max(16, limit))
    }
    /// Controls narration vs. action ordering in `.reply` system prompt (`SKYDIVE_REPLY_ACTION_ORDER`:
    /// `action_before_reply` default | `reply_before_action`).
    public var replyActionOrder: ReplyActionOrder {
        ReplyActionOrder.parse(self["SKYDIVE_REPLY_ACTION_ORDER"])
    }
    /// Optional sliding-window cap. By default, screenshots are appended until the batch watermark is reached.
    public var responsesMaxRetainedScreenshots: Int? {
        guard let raw = self["SKYDIVE_RESPONSES_MAX_SCREENSHOTS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "0", "off", "false", "none", "unlimited":
            return nil
        default:
            if let v = Int(raw), v > 0 {
                return min(ResponsesConversationWindow.maxAllowedRetainedScreenshots, v)
            }
            return nil
        }
    }
    /// Batch watermark threshold (`SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD`, default `12`) triggering
    /// prompt-cache-friendly screenshot compaction when per-turn sliding pruning is disabled.
    public var responsesImageWatermarkThreshold: Int {
        guard let raw = self["SKYDIVE_RESPONSES_IMAGE_WATERMARK_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let v = Int(raw), v >= 2 else {
            return ResponsesConversationWindow.imageWatermarkThreshold
        }
        return ResponsesConversationWindow.clampWatermarkThreshold(v)
    }
    /// Number of newest screenshots retained after a batch watermark compaction
    /// (`SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN`, default `4`, clamped strictly below `responsesImageWatermarkThreshold`).
    public var responsesImageWatermarkRetainCount: Int {
        let threshold = responsesImageWatermarkThreshold
        let requested: Int
        if let raw = self["SKYDIVE_RESPONSES_IMAGE_WATERMARK_RETAIN"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty,
           let v = Int(raw), v >= ResponsesConversationWindow.minRetainedScreenshots {
            requested = v
        } else {
            requested = ResponsesConversationWindow.imageWatermarkRetainCount
        }
        return ResponsesConversationWindow.clampWatermarkRetainCount(requested, threshold: threshold)
    }
    /// `.env`-only A/B pipeline preset (`SKYDIVE_VOICE_PIPELINE`: `local_vad` | `azure_semantic_vad`).
    public var voicePipeline: VoicePipelinePreset {
        VoicePipelinePreset.parse(self["SKYDIVE_VOICE_PIPELINE"])
    }
    public var transcriptionModel: String {
        if let raw = self["SKYDIVE_TRANSCRIPTION_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !raw.isEmpty {
            return raw
        }
        switch voicePipeline {
        case .localVAD:
            return "azure-streaming-asr"
        case .azureSemanticVAD:
            return "azure-speech-streaming"
        }
    }
    public var transcriptionVAD: String {
        if let explicit = self["SKYDIVE_TRANSCRIPTION_VAD"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !explicit.isEmpty {
            switch explicit {
            case "client_energy", "server_vad", "azure_semantic_vad", "manual":
                return explicit
            default:
                break
            }
        }
        switch voicePipeline {
        case .localVAD:
            return "client_energy"
        case .azureSemanticVAD:
            return "azure_semantic_vad"
        }
    }
    public var transcriptionTurnDetectionMode: AzureTurnDetectionMode {
        switch transcriptionVAD {
        case "server_vad":
            return .serverVAD(type: "server_vad", silenceDurationMs: vadSilenceMs)
        case "azure_semantic_vad":
            return .serverVAD(type: "azure_semantic_vad", silenceDurationMs: vadSilenceMs)
        case "manual":
            return .manualCommit
        default:
            return .clientEnergyVAD
        }
    }
    public var vadSilenceMs: Int {
        int("SKYDIVE_VAD_SILENCE_MS", default: 200)
    }
    public static let defaultVADMinUtterancePeakRMS: Double = 0.015
    public static let defaultVADActiveTurnMinPeakRMS: Double = 0.024
    public static let maxVADPeakRMSThreshold: Double = 0.5
    public static let defaultSmartTurnProbeSilenceMs: Int = 480
    public static let defaultSmartTurnRecheckIntervalMs: Int = 80
    public static let defaultSmartTurnEarlyMinSilenceMs: Int = 380
    public static let defaultSmartTurnEarlyThreshold: Double = 0.91
    public static let defaultSmartTurnTentativeCommitMs: Int = 800
    public static let defaultSmartTurnShadowProbesEnabled: Bool = false

    /// Explicit environment override for `SKYDIVE_SMART_TURN_PROBE_SILENCE_MS`, or `nil` when unset/invalid.
    public var smartTurnProbeSilenceMsOverride: Int? {
        guard let raw = self["SKYDIVE_SMART_TURN_PROBE_SILENCE_MS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw),
              parsed >= 0 else {
            return nil
        }
        return parsed
    }

    /// Standard trailing silence duration (ms) before running the standard Smart-Turn end-of-turn probe
    /// (`SKYDIVE_SMART_TURN_PROBE_SILENCE_MS`, default `480`).
    public var smartTurnProbeSilenceMs: Int {
        smartTurnProbeSilenceMsOverride ?? Self.defaultSmartTurnProbeSilenceMs
    }

    /// Explicit environment override for `SKYDIVE_SMART_TURN_RECHECK_INTERVAL_MS`, or `nil` when unset/invalid.
    public var smartTurnRecheckIntervalMsOverride: Int? {
        guard let raw = self["SKYDIVE_SMART_TURN_RECHECK_INTERVAL_MS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw),
              parsed >= 1 else {
            return nil
        }
        return parsed
    }

    /// Re-probe interval (ms) while trailing silence continues after an incomplete Smart-Turn prediction
    /// (`SKYDIVE_SMART_TURN_RECHECK_INTERVAL_MS`, default `80`).
    public var smartTurnRecheckIntervalMs: Int {
        smartTurnRecheckIntervalMsOverride ?? Self.defaultSmartTurnRecheckIntervalMs
    }

    /// Explicit environment override for `SKYDIVE_SMART_TURN_EARLY_MIN_SILENCE_MS`, or `nil` when unset/invalid.
    /// Accepts `"0"`, `"off"`, `"false"`, `"none"`, or `"disabled"` to disable early stepped Smart-Turn probing.
    public var smartTurnEarlyMinSilenceMsOverride: Int? {
        guard let raw = self["SKYDIVE_SMART_TURN_EARLY_MIN_SILENCE_MS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "0", "off", "false", "none", "disabled":
            return 0
        default:
            guard let parsed = Int(raw), parsed >= 0 else { return nil }
            return parsed
        }
    }

    /// Minimum trailing silence (ms) before running a stepped high-confidence early Smart-Turn probe
    /// (`SKYDIVE_SMART_TURN_EARLY_MIN_SILENCE_MS`, default `380`; `0` / `off` disables early probing).
    public var smartTurnEarlyMinSilenceMs: Int {
        smartTurnEarlyMinSilenceMsOverride ?? Self.defaultSmartTurnEarlyMinSilenceMs
    }

    /// Explicit environment override for `SKYDIVE_SMART_TURN_EARLY_THRESHOLD`, or `nil` when unset/invalid.
    public var smartTurnEarlyThresholdOverride: Double? {
        guard let raw = self["SKYDIVE_SMART_TURN_EARLY_THRESHOLD"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return nil
        }
        return min(1.0, max(0.0, parsed))
    }

    /// High-confidence completion probability threshold in `[0, 1]` required for early stepped Smart-Turn commits
    /// (`SKYDIVE_SMART_TURN_EARLY_THRESHOLD`, default `0.91`).
    public var smartTurnEarlyThreshold: Double {
        smartTurnEarlyThresholdOverride ?? Self.defaultSmartTurnEarlyThreshold
    }

    /// Explicit environment override for opt-in passive `240ms`/`320ms` Smart-Turn shadow probes
    /// (`SKYDIVE_SMART_TURN_SHADOW_PROBES`), or `nil` when unset/invalid.
    public var smartTurnShadowProbesEnabledOverride: Bool? {
        guard let raw = self["SKYDIVE_SMART_TURN_SHADOW_PROBES"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return nil
        }
        switch raw {
        case "0", "false", "off", "no", "disabled":
            return false
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return nil
        }
    }

    /// Enables observation-only passive Smart-Turn shadow telemetry probes at `240ms` and `320ms`
    /// (`SKYDIVE_SMART_TURN_SHADOW_PROBES`, default `false` opt-in). Never triggers early commits below `380ms`.
    public var smartTurnShadowProbesEnabled: Bool {
        smartTurnShadowProbesEnabledOverride ?? Self.defaultSmartTurnShadowProbesEnabled
    }

    /// Explicit environment override for `SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS`, or `nil` when unset/invalid.
    /// Accepts `"0"`, `"off"`, `"false"`, `"none"`, or `"disabled"` to disable tentative ASR commits cleanly.
    public var smartTurnTentativeCommitMsOverride: Int? {
        guard let raw = self["SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        switch raw.lowercased() {
        case "0", "off", "false", "none", "disabled":
            return 0
        default:
            guard let parsed = Int(raw), parsed >= 0 else { return nil }
            return parsed
        }
    }

    /// Trailing silence duration (ms) at which a tentative ASR commit starts while keeping the
    /// parallel continuation guard active up to `smartTurnMaxSilenceMs`
    /// (`SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS`, default `800`; `0` / `off` / `false` / `disabled` disables).
    public var smartTurnTentativeCommitMs: Int {
        smartTurnTentativeCommitMsOverride ?? Self.defaultSmartTurnTentativeCommitMs
    }
    /// Minimum utterance peak linear RMS required for a completed local-VAD utterance to commit to ASR
    /// (`SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS`, default `0.015`, clamped to `0.0...0.5`; `0` disables).
    public var vadMinUtterancePeakRMS: Double {
        guard let raw = self["SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return Self.defaultVADMinUtterancePeakRMS
        }
        return min(Self.maxVADPeakRMSThreshold, max(0.0, parsed))
    }
    /// Stricter near-field utterance peak linear RMS required to interrupt an already-active turn
    /// (`SKYDIVE_VAD_ACTIVE_TURN_MIN_PEAK_RMS`, default `0.024`, clamped to `0.0...0.5`; `0` disables).
    public var vadActiveTurnMinPeakRMS: Double {
        guard let raw = self["SKYDIVE_VAD_ACTIVE_TURN_MIN_PEAK_RMS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return Self.defaultVADActiveTurnMinPeakRMS
        }
        return min(Self.maxVADPeakRMSThreshold, max(0.0, parsed))
    }
    /// Enables local Silero VAD CoreML frame-level speech detection (`SKYDIVE_SILERO_VAD`, default `true`).
    public var sileroVADEnabled: Bool {
        bool("SKYDIVE_SILERO_VAD", default: true)
    }
    /// Optional explicit path to a compiled `silero_vad.mlmodelc` directory (`SKYDIVE_SILERO_VAD_MODEL_PATH`).
    public var sileroVADModelPath: String? {
        let raw = self["SKYDIVE_SILERO_VAD_MODEL_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }
    /// Local idle silence duration (seconds) before proactively closing the idle transcription WebSocket
    /// into `.dormant` (`SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS`, default `60.0`; `<= 0` disables).
    public var transcriptionIdleDormancySeconds: Double {
        guard let raw = self["SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return 60.0
        }
        return parsed > 0 ? parsed : 0.0
    }
    /// Optional explicit language override (`SKYDIVE_STT_LANG`) for standalone `azure-streaming-asr`.
    /// Returns `nil` when unset or blank so Azure Voice Live v1 uses auto-language detection.
    public var transcriptionLanguage: String? {
        let raw = self["SKYDIVE_STT_LANG"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }
    public var overlayCapturable: Bool { bool("SKYDIVE_OVERLAY_CAPTURABLE", default: true) }
    /// Opt-in client-side VAD commit barrier (`SKYDIVE_VOICE_HOLD_ENABLED`, default `false`).
    /// Disabled by default to align with Original ChatGPT Skydive and avoid freezing mid-speech
    /// compound execution; `<40ms` partial Fast Brake, Confirm Gate, Physical Input Yield, and
    /// Double-Escape remain unconditionally active.
    public var voiceHoldEnabled: Bool { bool("SKYDIVE_VOICE_HOLD_ENABLED", default: false) }
    public static let defaultContinuationSpeechHoldMs: Double = 2800.0
    /// Bounded hold window (`SKYDIVE_CONTINUATION_SPEECH_HOLD_MS`, default `2800` ms; `0` disables)
    /// at the continuation boundary after an app switch or short prep step when the user is actively
    /// speaking a follow-up voice utterance, coalescing the arriving Final into the next round instead
    /// of firing a wasted `stop`-only cloud request.
    public var continuationSpeechHoldMs: Double {
        guard let raw = self["SKYDIVE_CONTINUATION_SPEECH_HOLD_MS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return Self.defaultContinuationSpeechHoldMs
        }
        return min(max(parsed, 0.0), 5000.0)
    }
    /// Maximum LLM continuation turns per user request (`SKYDIVE_MAX_CONTINUATION_TURNS`, default `150`; `0` disables the turn cap).
    public var maxContinuationTurns: Int {
        guard let raw = self["SKYDIVE_MAX_CONTINUATION_TURNS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw),
              parsed >= 0 else {
            return DesktopSession.defaultMaxContinuationTurns
        }
        return parsed
    }
    /// Safety cap on atomic commands executed within a single LLM response batch (`SKYDIVE_MAX_COMMANDS_PER_BATCH`, default `100`).
    public var maxCommandsPerBatch: Int {
        guard let raw = self["SKYDIVE_MAX_COMMANDS_PER_BATCH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw),
              parsed >= 1 else {
            return DesktopSession.defaultMaxCommandsPerBatch
        }
        return parsed
    }
    /// Phase 0 benchmark sweet spot (`1056×594`, 33×19 32px patches): cuts uncached vision tokens
    /// by ~42% vs `1280×840` composite while preserving full 2048 & desktop coordinate accuracy.
    public static let defaultCaptureMaxWidth: Int = 1056
    public static let minCaptureMaxWidth: Int = 640

    public static func parseResponsesImageDetail(_ raw: String?) -> ResponsesImageDetail {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !raw.isEmpty else {
            return .auto
        }
        return ResponsesImageDetail(rawValue: raw) ?? .auto
    }

    /// Vision image detail level (`SKYDIVE_IMAGE_DETAIL`: `auto` | `low` | `high`, default `auto`).
    public var responsesImageDetail: ResponsesImageDetail {
        Self.parseResponsesImageDetail(self["SKYDIVE_IMAGE_DETAIL"])
    }

    /// Enables isolated 1-token Tier-1 KV Prompt Cache warmup on `/openai/v1/responses`
    /// (`SKYDIVE_KV_WARMUP`, default `true`) to eliminate cold turn-1 TTFT latency penalty.
    public var kvWarmupEnabled: Bool {
        bool("SKYDIVE_KV_WARMUP", default: true)
    }

    /// Enables speech-start (`voice.speech_started`) static-desktop visual KV Prompt Cache warmup
    /// (`SKYDIVE_VISUAL_KV_WARMUP`, default `true`; `"0"` / `"false"` / `"off"` / `"no"` / `"disabled"` disables).
    public var visualKVWarmupEnabled: Bool {
        guard let raw = self["SKYDIVE_VISUAL_KV_WARMUP"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return true
        }
        switch raw {
        case "0", "false", "off", "no", "disabled":
            return false
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return true
        }
    }

    /// Enables isolated Partial ASR speculative inference with a Final verification gate
    /// (`SKYDIVE_SPECULATIVE_PARTIAL_ASR`, default `true`; `"0"` / `"false"` / `"off"` disables cleanly).
    public var speculativePartialASREnabled: Bool {
        guard let raw = self["SKYDIVE_SPECULATIVE_PARTIAL_ASR"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return true
        }
        switch raw {
        case "0", "false", "off", "no", "disabled":
            return false
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return true
        }
    }

    // MARK: - Cloud Microsoft-Decision-1.1 Pre-Dispatch Sidecar (RT8 v2.0)

    public static let defaultDecisionDeployment: String = "ms-decision-1-1"
    public static let defaultDecisionMinElapsedMs: Double = 450.0
    public static let defaultLocalDecisionMinElapsedMs: Double = 0.0
    public static let defaultDecisionCadenceMs: Double = 200.0
    public static let defaultLocalDecisionCadenceMs: Double = 0.0
    public static let defaultDecisionThreshold: Double = 0.85
    public static let defaultGemmaDecisionThreshold: Double = 0.85
    public static let defaultDecisionTimeoutMs: Double = 850.0

    public enum DecisionBackend: String, Sendable {
        case cloud, local, invalid
    }

    public var decisionBackend: DecisionBackend {
        guard let raw = self["SKYDIVE_DECISION_BACKEND"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return .cloud }
        return DecisionBackend(rawValue: raw.lowercased()) ?? .invalid
    }

    public var decisionLocalURL: URL? {
        let trimmed = self["SKYDIVE_DECISION_LOCAL_URL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = (trimmed?.isEmpty == false) ? trimmed! : "http://127.0.0.1:8088"
        guard var parts = URLComponents(string: raw),
              parts.scheme?.lowercased() == "http",
              let host = parts.percentEncodedHost?.lowercased(),
              ["127.0.0.1", "localhost", "[::1]"].contains(host),
              parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
              parts.path.isEmpty || parts.path == "/",
              (1...65535).contains(parts.port ?? 80) else { return nil }
        // Pin localhost to loopback rather than resolving a hostname at request time.
        if host == "localhost" { parts.host = "127.0.0.1" }
        return parts.url
    }

    /// Effective Layer-1 voice decision mode (`off` | `active`).
    /// Defaults to `active` for `local` (Gemma 4 E2B) or a configured `cloud` deployment, and `off` otherwise.
    public var cloudDecisionMode: CloudDecisionMode {
        let deploymentConfigured = (self["SKYDIVE_DECISION_DEPLOYMENT"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .isEmpty == false)
        let backend = decisionBackend
        return CloudDecisionMode.parse(
            self["SKYDIVE_CLOUD_DECISION_MODE"],
            deploymentConfigured: backend == .local || (backend == .cloud && deploymentConfigured)
        )
    }

    /// Optional explicit Foundry endpoint override (`SKYDIVE_DECISION_ENDPOINT`). When unset, derived from
    /// `SKYDIVE_RESPONSES_ENDPOINT` / `AZURE_OPENAI_ENDPOINT` normalized to `*.services.ai.azure.com`.
    public var decisionEndpoint: String? {
        let raw = self["SKYDIVE_DECISION_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Deployment name for `Microsoft-Decision-1.1` (`SKYDIVE_DECISION_DEPLOYMENT`, default `"ms-decision-1-1"`).
    public var decisionDeployment: String {
        let raw = self["SKYDIVE_DECISION_DEPLOYMENT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : Self.defaultDecisionDeployment
    }

    /// Optional explicit API key for `Microsoft-Decision-1.1` (`SKYDIVE_DECISION_API_KEY`).
    public var decisionApiKey: String? {
        let raw = self["SKYDIVE_DECISION_API_KEY"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Minimum voice chain elapsed duration (ms) before polling Decision (`SKYDIVE_DECISION_MIN_ELAPSED_MS`,
    /// default `450` for `cloud` and `0` for `local` Gemma).
    public var decisionMinElapsedMs: Double {
        let fallback = (decisionBackend == .local)
            ? Self.defaultLocalDecisionMinElapsedMs
            : Self.defaultDecisionMinElapsedMs
        guard let raw = self["SKYDIVE_DECISION_MIN_ELAPSED_MS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite,
              parsed >= 0.0 else {
            return fallback
        }
        return parsed
    }

    /// Minimum interval (ms) between Decision requests (`SKYDIVE_DECISION_CADENCE_MS`,
    /// default `200` for `cloud` and `0` for `local` Gemma).
    public var decisionCadenceMs: Double {
        let fallback = (decisionBackend == .local)
            ? Self.defaultLocalDecisionCadenceMs
            : Self.defaultDecisionCadenceMs
        guard let raw = self["SKYDIVE_DECISION_CADENCE_MS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite,
              parsed >= 0.0 else {
            return fallback
        }
        return parsed
    }

    /// Calibrated `can_start_now` probability threshold in `[0, 1]` (`SKYDIVE_DECISION_THRESHOLD`, default `0.85`).
    public var decisionThreshold: Double {
        guard let raw = self["SKYDIVE_DECISION_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return Self.defaultDecisionThreshold
        }
        return min(1.0, max(0.0, parsed))
    }

    /// Calibrated Gemma `can_start_now` probability threshold in `(0, 1)` (`SKYDIVE_GEMMA_DECISION_THRESHOLD`,
    /// default `0.85`). Unset, blank, non-finite, or out-of-range values fall back to `0.85`.
    public var gemmaDecisionThreshold: Double {
        guard let raw = self["SKYDIVE_GEMMA_DECISION_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite,
              parsed > 0.0,
              parsed < 1.0 else {
            return Self.defaultGemmaDecisionThreshold
        }
        return parsed
    }

    /// Logical timeout (ms) before abstaining while leaving the HTTP/2 request shielded (`SKYDIVE_DECISION_TIMEOUT_MS`, default `850`).
    public var decisionTimeoutMs: Double {
        guard let raw = self["SKYDIVE_DECISION_TIMEOUT_MS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite,
              parsed >= 10.0 else {
            return Self.defaultDecisionTimeoutMs
        }
        return parsed
    }

    /// Consistent per-session screenshot capture width (`SKYDIVE_CAPTURE_MAX_WIDTH`, default `1056`,
    /// clamped to `640...1600`). Keeping this constant across turns avoids mid-session `setInstructions`
    /// churn that would invalidate Azure Prompt Cache.
    public var captureMaxWidth: Int {
        guard let raw = self["SKYDIVE_CAPTURE_MAX_WIDTH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw) else {
            return Self.defaultCaptureMaxWidth
        }
        return min(ScreenCaptureManager.highDetailMaxWidth, max(Self.minCaptureMaxWidth, parsed))
    }

    /// Maximum screenshots attached per continuation turn (`SKYDIVE_MAX_BATCH_SCREENSHOTS`, default `1`; set `2..5` for multi-frame debugging).
    public var maxBatchScreenshots: Int {
        guard let raw = self["SKYDIVE_MAX_BATCH_SCREENSHOTS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Int(raw),
              parsed >= 1 else {
            return DesktopSession.defaultMaxBatchScreenshots
        }
        return min(5, parsed)
    }
    public var telemetryEnabled: Bool { (self["SKYDIVE_TELEMETRY"] ?? "1") != "0" }
    public var telemetryDir: String? { self["SKYDIVE_TELEMETRY_DIR"] }
    public var telemetryKeepText: Bool { (self["SKYDIVE_TELEMETRY_TEXT"] ?? "1") != "0" }
    public var telemetrySaveScreenshots: Bool { (self["SKYDIVE_TELEMETRY_SCREENSHOTS"] ?? "1") != "0" }
    /// Global voice summon hotkey (`SKYDIVE_VOICE_HOTKEY`, default `ctrl+opt+space` / `⌃⌥Space`).
    public var voiceHotkey: VoiceHotkeySpec { VoiceHotkeySpec.parse(self["SKYDIVE_VOICE_HOTKEY"]) }
    public var voiceHotkeyDisplayLabel: String { voiceHotkey.displayLabel }

    /// Opt-in Enterprise Guardrail mode (`SKYDIVE_ENTERPRISE_GUARDRAIL`, default `false`).
    /// Standard mode (`false`) applies zero local confirmation interception on normal demos/2048/drawing.
    /// When explicitly enabled (`1`/`true`/`yes`/`on`/`enabled`), verified high-confidence irreversible
    /// actions are upgraded into a fail-closed local `.hardApproval` confirmation gate.
    public var enterpriseGuardrailEnabled: Bool {
        guard let raw = self["SKYDIVE_ENTERPRISE_GUARDRAIL"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return false
        }
        switch raw {
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return false
        }
    }

    /// Scoped physical input quiet periods (ms) configurable via `SKYDIVE_POINTER_QUIET_MS`,
    /// `SKYDIVE_KEYBOARD_QUIET_MS`, and `SKYDIVE_CLICK_QUIET_MS` (with UserDefaults fallback
    /// `skydive.{pointer,keyboard,click}QuietPeriodMilliseconds`; defaults `300 / 500 / 600` ms,
    /// `0` allowed while strictly preserving `pictureTime > pictureRequiredAfter`).
    public var physicalInputQuietPeriods: PhysicalInputMonitor.QuietPeriods {
        resolvePhysicalInputQuietPeriods(userDefaults: .standard)
    }

    public func resolvePhysicalInputQuietPeriods(
        userDefaults: UserDefaults = .standard
    ) -> PhysicalInputMonitor.QuietPeriods {
        func resolve(envKey: String, defaultsKey: String, fallback: Int) -> Int {
            if let raw = self[envKey]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !raw.isEmpty,
               let parsed = Int(raw), parsed >= 0 {
                return parsed
            }
            if let obj = userDefaults.object(forKey: defaultsKey) as? NSNumber {
                let value = obj.intValue
                if value >= 0 { return value }
            }
            return fallback
        }
        return PhysicalInputMonitor.QuietPeriods(
            pointerMs: resolve(
                envKey: "SKYDIVE_POINTER_QUIET_MS",
                defaultsKey: "skydive.pointerQuietPeriodMilliseconds",
                fallback: PhysicalInputMonitor.QuietPeriods.defaultPointerMs
            ),
            keyboardMs: resolve(
                envKey: "SKYDIVE_KEYBOARD_QUIET_MS",
                defaultsKey: "skydive.keyboardQuietPeriodMilliseconds",
                fallback: PhysicalInputMonitor.QuietPeriods.defaultKeyboardMs
            ),
            clickMs: resolve(
                envKey: "SKYDIVE_CLICK_QUIET_MS",
                defaultsKey: "skydive.clickQuietPeriodMilliseconds",
                fallback: PhysicalInputMonitor.QuietPeriods.defaultClickMs
            )
        )
    }

    // MARK: - Speaker Embedding (CAM++ v2 CoreML)

    public static let defaultSpeakerOwnerHighThreshold: Float = 0.62
    public static let defaultSpeakerOwnerMediumThreshold: Float = 0.48
    public static let defaultSpeakerOverlapCosineThreshold: Float = 0.35
    public static let defaultSpeakerAutoEnrollMinSNRDB: Double = 15.0

    /// Enables on-device CoreML CAM++ speaker embedding engine (`SKYDIVE_SPEAKER_EMBEDDING`, default `true`).
    /// Degrades gracefully (`isAvailable == false`) when model files are absent on disk.
    public var speakerEmbeddingEnabled: Bool {
        guard let raw = self["SKYDIVE_SPEAKER_EMBEDDING"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return true
        }
        switch raw {
        case "0", "false", "off", "no", "disabled":
            return false
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return true
        }
    }

    /// Optional directory containing `CamPlusPreprocessor_v2.mlmodelc` and `CamPlusPlus_v2.mlmodelc`
    /// (`SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR`).
    public var speakerEmbeddingModelsDir: String? {
        let raw = self["SKYDIVE_SPEAKER_EMBEDDING_MODELS_DIR"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// High-confidence Owner cosine similarity threshold (`SKYDIVE_SPEAKER_OWNER_HIGH_THRESHOLD`, default `0.62`).
    public var speakerOwnerHighThreshold: Float {
        guard let raw = self["SKYDIVE_SPEAKER_OWNER_HIGH_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Float(raw),
              parsed.isFinite else {
            return Self.defaultSpeakerOwnerHighThreshold
        }
        return min(1.0, max(0.0, parsed))
    }

    /// Medium-confidence Owner cosine similarity threshold (`SKYDIVE_SPEAKER_OWNER_MEDIUM_THRESHOLD`, default `0.48`,
    /// clamped never to exceed `speakerOwnerHighThreshold`).
    public var speakerOwnerMediumThreshold: Float {
        let high = speakerOwnerHighThreshold
        guard let raw = self["SKYDIVE_SPEAKER_OWNER_MEDIUM_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Float(raw),
              parsed.isFinite else {
            return min(high, Self.defaultSpeakerOwnerMediumThreshold)
        }
        return min(high, max(0.0, parsed))
    }

    /// Consecutive 1.5 s window cosine threshold below which an utterance is flagged as mixed/overlapping speech
    /// (`SKYDIVE_SPEAKER_OVERLAP_COSINE_THRESHOLD`, default `0.35`).
    public var speakerOverlapCosineThreshold: Float {
        guard let raw = self["SKYDIVE_SPEAKER_OVERLAP_COSINE_THRESHOLD"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Float(raw),
              parsed.isFinite else {
            return Self.defaultSpeakerOverlapCosineThreshold
        }
        return min(1.0, max(-1.0, parsed))
    }

    /// Minimum dynamic SNR (dB) required for silent Owner voiceprint auto-enrollment
    /// (`SKYDIVE_SPEAKER_AUTO_ENROLL_MIN_SNR_DB`, default `15.0`).
    /// Overrides can only tighten (raise) the `15.0 dB` safety floor, never weaken it.
    public var speakerAutoEnrollMinSNRDB: Double {
        guard let raw = self["SKYDIVE_SPEAKER_AUTO_ENROLL_MIN_SNR_DB"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let parsed = Double(raw),
              parsed.isFinite else {
            return Self.defaultSpeakerAutoEnrollMinSNRDB
        }
        return min(60.0, max(Self.defaultSpeakerAutoEnrollMinSNRDB, parsed))
    }

    // MARK: - Voice Admission Policy & Dual-Rail Cloud Diarization (RT4)

    /// Runtime mode for speaker verification & addressee admission
    /// (`SKYDIVE_SPEAKER_ADMISSION_MODE`: `shadow` | `active` | `off`, default `shadow`).
    public var speakerAdmissionMode: SpeakerAdmissionRuntimeMode {
        SpeakerAdmissionRuntimeMode.parse(self["SKYDIVE_SPEAKER_ADMISSION_MODE"])
    }

    /// Default voice interaction mode (`SKYDIVE_VOICE_INTERACTION_MODE`: `personal` | `meeting_assist` | `push_to_talk`, default `personal`).
    public var voiceInteractionMode: VoiceInteractionMode {
        VoiceInteractionMode.parse(self["SKYDIVE_VOICE_INTERACTION_MODE"])
    }

    /// Opt-in selective Dual-Rail cloud diarization (`SKYDIVE_DUAL_RAIL_DIARIZATION_ENABLED`, default `false`).
    public var dualRailDiarizationEnabled: Bool {
        guard let raw = self["SKYDIVE_DUAL_RAIL_DIARIZATION_ENABLED"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !raw.isEmpty else {
            return false
        }
        switch raw {
        case "1", "true", "yes", "on", "enabled":
            return true
        default:
            return false
        }
    }

    /// Standalone Voice Live diarization model selector (`SKYDIVE_DUAL_RAIL_MODEL`, default `mai-transcribe-2`).
    public var dualRailModel: String {
        let raw = self["SKYDIVE_DUAL_RAIL_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw! : DualRailDiarizationConfiguration.defaultModel
    }

    /// Optional regional endpoint override for Dual-Rail cloud diarization (`SKYDIVE_DUAL_RAIL_ENDPOINT`, e.g. `canadacentral`),
    /// falling back to `AZURE_OPENAI_ENDPOINT` when unset.
    public var dualRailEndpoint: String? {
        let raw = self["SKYDIVE_DUAL_RAIL_ENDPOINT"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (raw?.isEmpty == false) ? raw : nil
    }

    /// Optional comma- or newline-delimited biasing keywords for Dual-Rail diarization (`SKYDIVE_DUAL_RAIL_KEYWORDS`).
    public var dualRailKeywords: [String] {
        guard let raw = self["SKYDIVE_DUAL_RAIL_KEYWORDS"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return []
        }
        return raw
            .components(separatedBy: CharacterSet(charactersIn: ",\n;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    /// Extract the Azure resource prefix (e.g. `https://myres.openai.azure.com/` -> `myres`)
    public var azureResourceHostPrefix: String? {
        guard let ep = azureEndpoint else { return nil }
        let host = URL(string: ep)?.host ?? ep.replacingOccurrences(of: "https://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return host.split(separator: ".").first.map(String.init)
    }
}
