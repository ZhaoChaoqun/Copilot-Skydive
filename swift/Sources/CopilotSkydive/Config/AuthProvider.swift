import Foundation

/// Resolves authentication headers for Azure OpenAI / Azure Voice Live / Azure Foundry GPT Live / OpenAI.
/// Caches Entra ID bearer tokens per resource/scope fetched via `az account get-access-token` to avoid repeated CLI latency.
public actor AuthProvider {
    public static let cognitiveServicesResource = "https://cognitiveservices.azure.com"
    public static let foundryTokenScope = "https://ai.azure.com/.default"
    public static let foundryPreviewHeaderName = "Foundry-Features"
    public static let foundryPreviewHeaderValue = "VoiceAgents=V1Preview"

    private struct CachedToken {
        let token: String
        let expiresAt: Date
    }

    private let config: EnvConfig
    private var tokenCache: [String: CachedToken] = [:]

    public init(config: EnvConfig) {
        self.config = config
    }

    public func azureHeaders() async throws -> [String: String] {
        if let key = config.azureApiKey {
            return ["api-key": key]
        }
        let token = try await entraToken(resource: Self.cognitiveServicesResource)
        return ["Authorization": "Bearer \(token)"]
    }

    public func foundryAccessToken() async throws -> String {
        if let envToken = config.foundryAccessToken, !envToken.isEmpty {
            return envToken
        }
        return try await entraToken(scope: Self.foundryTokenScope)
    }

    /// Constructs the native Foundry GPT Live WebSocket URL:
    /// `wss://<host>/api/projects/<project>/agents/<agent>/endpoint/protocols/voice/live/sessions?api-version=<v>`
    public static func buildGptLiveURL(
        projectEndpoint: String?,
        agentName: String,
        apiVersion: String = "v1",
        customURL: String? = nil
    ) throws -> URL {
        if let customURL = customURL?.trimmingCharacters(in: .whitespacesAndNewlines), !customURL.isEmpty {
            guard let url = URL(string: customURL) else {
                throw AuthError.invalidURL(customURL)
            }
            return url
        }

        guard let rawEndpoint = projectEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawEndpoint.isEmpty else {
            throw AuthError.missingGptLiveEndpoint
        }

        let trimmedBase = rawEndpoint.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let wsBase: String
        if trimmedBase.lowercased().hasPrefix("https://") {
            wsBase = "wss://" + trimmedBase.dropFirst("https://".count)
        } else if trimmedBase.lowercased().hasPrefix("http://") {
            wsBase = "ws://" + trimmedBase.dropFirst("http://".count)
        } else if trimmedBase.lowercased().hasPrefix("wss://") || trimmedBase.lowercased().hasPrefix("ws://") {
            wsBase = trimmedBase
        } else {
            wsBase = "wss://" + trimmedBase
        }

        let cleanAgent = agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveAgent = cleanAgent.isEmpty ? "copilot-skydive-live" : cleanAgent
        let pathAllowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))
        let encodedAgent = effectiveAgent.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? effectiveAgent
        let cleanApiVer = apiVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveApiVer = cleanApiVer.isEmpty ? "v1" : cleanApiVer
        let encodedApiVer = effectiveApiVer.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? effectiveApiVer

        let urlStr = "\(wsBase)/agents/\(encodedAgent)/endpoint/protocols/voice/live/sessions?api-version=\(encodedApiVer)"
        guard let url = URL(string: urlStr) else {
            throw AuthError.invalidURL(urlStr)
        }
        return url
    }

    public func gptLiveTarget() async throws -> (url: URL, headers: [String: String]) {
        let url = try Self.buildGptLiveURL(
            projectEndpoint: config.foundryProjectEndpoint,
            agentName: config.gptLiveAgentName,
            apiVersion: config.gptLiveApiVersion,
            customURL: config.customRealtimeURL
        )
        let token = try await foundryAccessToken()
        let headers: [String: String] = [
            "Authorization": "Bearer \(token)",
            Self.foundryPreviewHeaderName: Self.foundryPreviewHeaderValue,
        ]
        return (url, headers)
    }

    public func realtimeTarget() async throws -> (url: URL, headers: [String: String], isVoiceLive: Bool) {
        if let azureEp = config.azureEndpoint {
            let headers = try await azureHeaders()
            let dep = config.azureRealtimeDeployment.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.azureRealtimeDeployment
            if config.backend == "voicelive", let prefix = config.azureResourceHostPrefix {
                let apiVer = config.voiceLiveApiVersion
                let urlStr = config.customRealtimeURL ?? "wss://\(prefix).cognitiveservices.azure.com/voice-live/realtime?api-version=\(apiVer)&model=\(dep)"
                guard let url = URL(string: urlStr) else {
                    throw AuthError.invalidURL(urlStr)
                }
                return (url, headers, true)
            } else {
                let host = URL(string: azureEp)?.host ?? azureEp.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                let urlStr = config.customRealtimeURL ?? "wss://\(host)/openai/v1/realtime?model=\(dep)"
                guard let url = URL(string: urlStr) else {
                    throw AuthError.invalidURL(urlStr)
                }
                return (url, headers, false)
            }
        }
        if let key = config.openAIApiKey {
            let model = config.openAIModel.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? config.openAIModel
            let urlStr = config.customRealtimeURL ?? "wss://api.openai.com/v1/realtime?model=\(model)"
            guard let url = URL(string: urlStr) else {
                throw AuthError.invalidURL(urlStr)
            }
            return (url, ["Authorization": "Bearer \(key)"], false)
        }
        throw AuthError.missingCredentials
    }

    /// Identifies which Entra token resource/scope `prewarm()` will fetch for the given config, or `nil` when not applicable.
    public static func prewarmTargetIdentifier(for config: EnvConfig) -> String? {
        if config.isGptLiveBackend {
            guard config.foundryAccessToken == nil,
                  (config.foundryProjectEndpoint != nil || config.customRealtimeURL != nil) else {
                return nil
            }
            return Self.foundryTokenScope
        }
        if config.isResponsesDirectBackend {
            guard config.azureApiKey == nil,
                  (config.azureEndpoint != nil || config["SKYDIVE_TRANSCRIPTION_URL"] != nil) else {
                return nil
            }
            return Self.cognitiveServicesResource
        }
        guard config.azureEndpoint != nil && config.azureApiKey == nil else { return nil }
        return Self.cognitiveServicesResource
    }

    public func prewarm() async {
        guard let target = Self.prewarmTargetIdentifier(for: config) else { return }
        if target == Self.foundryTokenScope {
            _ = try? await foundryAccessToken()
        } else {
            _ = try? await entraToken(resource: target)
        }
    }

    private func entraToken(resource: String) async throws -> String {
        let cacheKey = "resource:\(resource)"
        if let cached = tokenCache[cacheKey], Date().addingTimeInterval(180) < cached.expiresAt {
            return cached.token
        }
        let result = try await runAzTokenFetch(flag: "--resource", value: resource)
        tokenCache[cacheKey] = CachedToken(token: result.token, expiresAt: result.expiresAt)
        return result.token
    }

    private func entraToken(scope: String) async throws -> String {
        let cacheKey = "scope:\(scope)"
        if let cached = tokenCache[cacheKey], Date().addingTimeInterval(180) < cached.expiresAt {
            return cached.token
        }
        let result = try await runAzTokenFetch(flag: "--scope", value: scope)
        tokenCache[cacheKey] = CachedToken(token: result.token, expiresAt: result.expiresAt)
        return result.token
    }

    private func runAzTokenFetch(flag: String, value: String) async throws -> (token: String, expiresAt: Date) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let candidates = [
                    "/opt/homebrew/bin/az",
                    "/usr/local/bin/az",
                    "/usr/bin/az"
                ]
                let azPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })

                let proc = Process()
                if let azPath {
                    proc.executableURL = URL(fileURLWithPath: azPath)
                    proc.arguments = [
                        "account", "get-access-token",
                        flag, value,
                        "--output", "json"
                    ]
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    proc.arguments = [
                        "-lc",
                        "az account get-access-token \(flag) \(value) --output json"
                    ]
                }
                var env = ProcessInfo.processInfo.environment
                let extraPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
                env["PATH"] = extraPath + ":" + (env["PATH"] ?? "")
                proc.environment = env

                let stdout = Pipe()
                let stderr = Pipe()
                proc.standardOutput = stdout
                proc.standardError = stderr

                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    guard proc.terminationStatus == 0 else {
                        let errStr = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                        cont.resume(throwing: AuthError.azFailed(errStr.trimmingCharacters(in: .whitespacesAndNewlines)))
                        return
                    }
                    guard let obj = try JSONSerialization.jsonObject(with: outData) as? [String: Any],
                          let token = obj["accessToken"] as? String, !token.isEmpty else {
                        cont.resume(throwing: AuthError.azFailed("Empty accessToken in az output"))
                        return
                    }
                    let expires: Date
                    if let ts = obj["expires_on"] as? Double {
                        expires = Date(timeIntervalSince1970: ts)
                    } else if let tsInt = obj["expires_on"] as? Int {
                        expires = Date(timeIntervalSince1970: Double(tsInt))
                    } else {
                        expires = Date().addingTimeInterval(2400)
                    }
                    cont.resume(returning: (token, expires))
                } catch {
                    cont.resume(throwing: AuthError.azFailed(error.localizedDescription))
                }
            }
        }
    }
}

public enum AuthError: LocalizedError {
    case missingCredentials
    case missingGptLiveEndpoint
    case invalidURL(String)
    case azFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials:
            return "未配置 AZURE_OPENAI_ENDPOINT 或 OPENAI_API_KEY（请在 .env 中配置）"
        case .missingGptLiveEndpoint:
            return "未配置 SKYDIVE_FOUNDRY_PROJECT_ENDPOINT（请在 .env 中配置 Foundry 项目端点）"
        case .invalidURL(let s):
            return "无效的端点地址：\(s)"
        case .azFailed(let msg):
            return "Azure 登录凭证获取失败（请先执行 az login）：\(msg.prefix(120))"
        }
    }
}
