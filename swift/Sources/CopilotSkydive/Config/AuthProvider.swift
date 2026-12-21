import Foundation

/// Resolves authentication headers for Azure OpenAI / Azure Voice Live / Azure Speech / OpenAI.
/// Caches Entra ID bearer tokens fetched via `az account get-access-token` to avoid repeated CLI latency.
public actor AuthProvider {
    private let config: EnvConfig
    private var cachedToken: String?
    private var tokenExpiresAt: Date = .distantPast

    public init(config: EnvConfig) {
        self.config = config
    }

    public func azureHeaders() async throws -> [String: String] {
        if let key = config.azureApiKey {
            return ["api-key": key]
        }
        let token = try await entraToken()
        return ["Authorization": "Bearer \(token)"]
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

    public func prewarm() async {
        guard config.azureEndpoint != nil && config.azureApiKey == nil else { return }
        _ = try? await entraToken()
    }

    private func entraToken() async throws -> String {
        if let tok = cachedToken, Date().addingTimeInterval(180) < tokenExpiresAt {
            return tok
        }
        let result = try await runAzTokenFetch()
        cachedToken = result.token
        tokenExpiresAt = result.expiresAt
        return result.token
    }

    private func runAzTokenFetch() async throws -> (token: String, expiresAt: Date) {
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
                        "--resource", "https://cognitiveservices.azure.com",
                        "--output", "json"
                    ]
                } else {
                    proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
                    proc.arguments = [
                        "-lc",
                        "az account get-access-token --resource https://cognitiveservices.azure.com --output json"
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
    case invalidURL(String)
    case azFailed(String)

    public var errorDescription: String? {
        switch self {
        case .missingCredentials:
            return "未配置 AZURE_OPENAI_ENDPOINT 或 OPENAI_API_KEY（请在 .env 中配置）"
        case .invalidURL(let s):
            return "无效的端点地址：\(s)"
        case .azFailed(let msg):
            return "Azure 登录凭证获取失败（请先执行 az login）：\(msg.prefix(120))"
        }
    }
}
