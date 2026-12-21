import Foundation

/// Loads runtime configuration from process environment and `.env` files
/// (current working directory, project root next to app bundle, or ~/Library/Application Support/CopilotSkydive/.env).
public struct EnvConfig: Sendable {
    public static let shared: EnvConfig = EnvConfig.load()

    public let values: [String: String]

    public init(values: [String: String]) {
        self.values = values
    }

    public static func load(searchPaths: [URL] = defaultEnvPaths()) -> EnvConfig {
        var merged: [String: String] = [:]
        // Lower-priority files first so higher-priority / process env win
        for url in searchPaths.reversed() {
            if let text = try? String(contentsOf: url, encoding: .utf8) {
                for (k, v) in parseDotEnv(text) {
                    merged[k] = v
                }
            }
        }
        for (k, v) in ProcessInfo.processInfo.environment {
            merged[k] = v
        }
        return EnvConfig(values: merged)
    }

    public static func defaultEnvPaths() -> [URL] {
        var paths: [URL] = []
        let fm = FileManager.default
        let cwd = URL(fileURLWithPath: fm.currentDirectoryPath)
        paths.append(cwd.appendingPathComponent(".env"))
        paths.append(cwd.deletingLastPathComponent().appendingPathComponent(".env"))

        if let resPath = Bundle.main.resourceURL {
            paths.append(resPath.appendingPathComponent(".env"))
        }
        if let projectDir = Bundle.main.object(forInfoDictionaryKey: "CopilotSkydiveProjectDir") as? String,
           !projectDir.isEmpty {
            paths.append(URL(fileURLWithPath: projectDir).appendingPathComponent(".env"))
        }
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            paths.append(appSupport.appendingPathComponent("CopilotSkydive/.env"))
        }
        return paths
    }

    public static func parseDotEnv(_ content: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in content.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            let cleanLine = line.hasPrefix("export ") ? String(line.dropFirst(7)) : line
            guard let eq = cleanLine.firstIndex(of: "=") else { continue }
            let key = String(cleanLine[..<eq]).trimmingCharacters(in: .whitespaces)
            var val = String(cleanLine[cleanLine.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            if (val.hasPrefix("\"") && val.hasSuffix("\"")) || (val.hasPrefix("'") && val.hasSuffix("'")) {
                if val.count >= 2 {
                    val = String(val.dropFirst().dropLast())
                }
            }
            if !key.isEmpty {
                result[key] = val
            }
        }
        return result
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
    public var azureRealtimeDeployment: String { self["AZURE_OPENAI_REALTIME_DEPLOYMENT"] ?? "gpt-realtime-1.5" }
    public var openAIApiKey: String? { self["OPENAI_API_KEY"] }
    public var openAIModel: String { self["SKYDIVE_MODEL"] ?? "gpt-realtime-2.1" }
    public var customRealtimeURL: String? { self["SKYDIVE_REALTIME_URL"] }
    public var backend: String { (self["SKYDIVE_BACKEND"] ?? "voicelive").lowercased() }
    public var isGptLiveBackend: Bool { backend == "gptlive" || backend == "gpt-live" }
    public var foundryProjectEndpoint: String? { self["SKYDIVE_FOUNDRY_PROJECT_ENDPOINT"] }
    public var gptLiveAgentName: String { self["SKYDIVE_GPT_LIVE_AGENT"] ?? "copilot-skydive-live" }
    public var gptLiveApiVersion: String { self["SKYDIVE_GPT_LIVE_API_VERSION"] ?? "v1" }
    public var foundryAccessToken: String? { self["SKYDIVE_FOUNDRY_ACCESS_TOKEN"] }
    public var explicitTLSMax12: Bool? {
        guard let raw = self["SKYDIVE_TLS_MAX_12"]?.lowercased() else { return nil }
        return raw == "1" || raw == "true" || raw == "yes"
    }
    public var gptLiveSilenceHeartbeatEnabled: Bool { bool("SKYDIVE_GPT_LIVE_SILENCE_HEARTBEAT", default: true) }
    public var voiceLiveApiVersion: String { self["SKYDIVE_VOICELIVE_API_VERSION"] ?? "2025-10-01" }
    public var vadType: String {
        if let explicit = self["SKYDIVE_VAD_TYPE"] { return explicit }
        return backend == "voicelive" ? "azure_semantic_vad" : "server_vad"
    }
    public var vadSilenceMs: Int {
        int("SKYDIVE_VAD_SILENCE_MS", default: backend == "voicelive" ? 200 : 380)
    }
    public var sttEngine: String { self["SKYDIVE_STT"] ?? "azure-speech" }
    public var sttLanguage: String { self["SKYDIVE_STT_LANG"] ?? "zh-CN" }
    public var keepScreenshots: Int { max(1, int("SKYDIVE_KEEP_SCREENSHOTS", default: 2)) }
    public var overlayCapturable: Bool { bool("SKYDIVE_OVERLAY_CAPTURABLE", default: true) }
    public var debugMode: Bool { bool("SKYDIVE_DEBUG", default: false) }
    public var strictSafety: Bool { bool("SKYDIVE_STRICT_SAFETY", default: false) }
    public var grounderDeployment: String? { self["SKYDIVE_GROUNDER"] }
    public var grounderEffort: String { self["SKYDIVE_GROUNDER_EFFORT"] ?? "low" }
    public var telemetryEnabled: Bool { (self["SKYDIVE_TELEMETRY"] ?? "1") != "0" }
    public var telemetryDir: String? { self["SKYDIVE_TELEMETRY_DIR"] }
    public var telemetryKeepText: Bool { (self["SKYDIVE_TELEMETRY_TEXT"] ?? "1") != "0" }
    public var telemetrySaveScreenshots: Bool { (self["SKYDIVE_TELEMETRY_SCREENSHOTS"] ?? "1") != "0" }
    public var dbPath: String? { self["SKYDIVE_DB_PATH"] }
    public var autoRecord: Bool { bool("SKYDIVE_AUTO_RECORD", default: true) }
    public var recordDir: String? { self["SKYDIVE_RECORD_DIR"] }
    public var recordAudio: Bool { bool("SKYDIVE_RECORD_AUDIO", default: true) }

    // Tiered Vision Pipeline (L0-L3) settings
    public var visionTieredEnabled: Bool { bool("COPILOT_VISION_TIERED_ENABLED", default: true) }
    public var visionRadarMinIntervalMs: Int { max(250, int("COPILOT_VISION_RADAR_MIN_INTERVAL_MS", default: 2000)) }
    public var visionRadarChangeThreshold: Double {
        min(1.0, max(0.01, double("COPILOT_VISION_RADAR_CHANGE_THRESHOLD", default: 0.15)))
    }
    public var visionHighMaxWidth: Int { max(512, int("COPILOT_VISION_HIGH_MAX_WIDTH", default: 1600)) }
    public var visionBudgetTokens: Int { max(1000, int("COPILOT_VISION_BUDGET_TOKENS", default: 28_000)) }
    public var visionMaxHighFramesBeforeCompaction: Int { max(1, int("COPILOT_VISION_MAX_HIGH_FRAMES", default: 16)) }
    /// Sliding-window screenshot retention for transports supporting `conversation.item.delete` (default 3).
    /// Respects explicit `COPILOT_VISION_KEEP_SCREENSHOTS` or `SKYDIVE_KEEP_SCREENSHOTS` overrides.
    public var visionKeepScreenshots: Int {
        if let raw = self["COPILOT_VISION_KEEP_SCREENSHOTS"], let v = Int(raw) {
            return max(1, v)
        }
        if let raw = self["SKYDIVE_KEEP_SCREENSHOTS"], let v = Int(raw) {
            return max(1, v)
        }
        return 3
    }

    /// Extract the Azure resource prefix (e.g. `https://myres.openai.azure.com/` -> `myres`)
    public var azureResourceHostPrefix: String? {
        guard let ep = azureEndpoint else { return nil }
        let host = URL(string: ep)?.host ?? ep.replacingOccurrences(of: "https://", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return host.split(separator: ".").first.map(String.init)
    }
}
