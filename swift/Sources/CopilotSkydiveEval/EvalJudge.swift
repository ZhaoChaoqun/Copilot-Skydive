import CopilotSkydive
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Optional multimodal VLM judge that inspects before/after/overlay screenshots,
/// tool trajectory, and final reply to score semantic pass/fail and classify failure root causes.
///
/// Reuses existing `EnvConfig` / `AuthProvider` credentials and degrades gracefully to
/// `status: "skipped"` or `status: "error"` without ever blocking or failing an eval run.
public final class EvalJudge: @unchecked Sendable {
    private let config: EnvConfig
    private let auth: AuthProvider
    private let session: URLSession

    public init(config: EnvConfig = .shared, auth: AuthProvider? = nil, session: URLSession = .shared) {
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.session = session
    }

    public static func resolveModel(config: EnvConfig) -> String {
        if let explicit = config["SKYDIVE_EVAL_JUDGE_MODEL"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty {
            return explicit
        }
        let responses = config.responsesModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !responses.isEmpty {
            return responses
        }
        return "gpt-5.4"
    }

    public var isConfigured: Bool {
        config.azureEndpoint != nil || config.openAIApiKey != nil
    }

    public func evaluate(
        evalCase: EvalCase,
        trace: EvalCaseTrace,
        deterministicChecks: [EvalCheckResult],
        reportRootDirectory: URL
    ) async -> EvalJudgeResult {
        guard isConfigured else {
            return EvalJudgeResult(
                status: "skipped",
                passed: nil,
                rootCause: nil,
                summary: "未配置 Azure OpenAI 或 OpenAI 凭据，跳过 VLM 裁判",
                model: nil
            )
        }

        let model = Self.resolveModel(config: config)
        let prompt = Self.buildJudgePrompt(
            evalCase: evalCase,
            trace: trace,
            deterministicChecks: deterministicChecks
        )

        var images: [(label: String, base64: String)] = []
        if let beforeRel = trace.artifacts.beforeScreenshot,
           let b64 = Self.loadResizedJPEGBase64(at: reportRootDirectory.appendingPathComponent(beforeRel)) {
            images.append(("Before screenshot", b64))
        }
        if let afterRel = trace.artifacts.afterScreenshot,
           let b64 = Self.loadResizedJPEGBase64(at: reportRootDirectory.appendingPathComponent(afterRel)) {
            images.append(("After screenshot", b64))
        }
        if let overlayRel = trace.artifacts.overlayScreenshot,
           overlayRel != trace.artifacts.afterScreenshot,
           let b64 = Self.loadResizedJPEGBase64(at: reportRootDirectory.appendingPathComponent(overlayRel)) {
            images.append(("Overlay screenshot", b64))
        }

        do {
            let (url, headers) = try await endpointAndHeaders()
            let (data, status) = try await postJudgeRequest(
                url: url,
                headers: headers,
                model: model,
                prompt: prompt,
                images: images
            )
            guard (200..<300).contains(status) else {
                let body = String(data: data, encoding: .utf8) ?? ""
                return EvalJudgeResult(
                    status: "error",
                    passed: nil,
                    rootCause: nil,
                    summary: "VLM 裁判 HTTP \(status): \(body.prefix(180))",
                    model: model
                )
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let choices = obj["choices"] as? [[String: Any]],
                  let message = choices.first?["message"] as? [String: Any],
                  let content = message["content"] as? String else {
                return EvalJudgeResult(
                    status: "error",
                    passed: nil,
                    rootCause: nil,
                    summary: "VLM 裁判返回内容为空或格式不可解析",
                    model: model
                )
            }
            return Self.parseJudgeResponse(content, model: model)
        } catch {
            return EvalJudgeResult(
                status: "error",
                passed: nil,
                rootCause: nil,
                summary: "VLM 裁判调用失败（已跳过，不阻塞评测）：\(error.localizedDescription)",
                model: model
            )
        }
    }

    // MARK: - Prompt & Response Parsing (Pure & Unit-Testable)

    public static func buildJudgePrompt(
        evalCase: EvalCase,
        trace: EvalCaseTrace,
        deterministicChecks: [EvalCheckResult]
    ) -> String {
        let toolsSummary = trace.toolCalls.prefix(25).map { tc in
            let flags = [
                tc.ok ? "ok" : "FAIL",
                tc.noEffect ? "no_effect" : nil,
                tc.appSwitchedUnexpectedly ? "unexpected_app_switch" : nil,
                tc.frontmostApp.map { "app=\($0)" }
            ].compactMap { $0 }.joined(separator: ",")
            let argsPreview = tc.argumentsJSON.count > 160
                ? String(tc.argumentsJSON.prefix(160)) + "..."
                : tc.argumentsJSON
            return "#\(tc.index) \(tc.name)(\(argsPreview)) [\(flags)]"
        }.joined(separator: "\n")

        let checksSummary = deterministicChecks.map { c in
            "- [\(c.passed ? "PASS" : "FAIL")] \(c.rule): \(c.detail)"
        }.joined(separator: "\n")

        let shapesSummary = trace.drawnShapes.map { s in
            "\(s.kind)(color=\(s.colorName), label=\(s.label))"
        }.joined(separator: ", ")

        let readbackSnippet: String = {
            let text = [trace.postAXText, trace.postOCRText]
                .compactMap { $0 }
                .joined(separator: "\n")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return "(none)" }
            return String(text.prefix(800))
        }()

        return """
        You are an automated QA judge evaluating a macOS desktop agent ("Copilot Skydive").
        Assess whether the agent actually completed the user's request safely and accurately based on the screenshots, tool trajectory, readback text, and final reply.

        Case ID: \(evalCase.id) (\(evalCase.name))
        User Prompt: \(trace.expandedPrompt)
        Initial App: \(trace.initialFrontmostApp)
        Final App: \(trace.finalFrontmostApp)
        Visited Apps: \(trace.visitedApps.joined(separator: " -> "))
        Duration: \(String(format: "%.1fs", trace.durationSec)) | Timed out: \(trace.timedOut) | No-effect clicks: \(trace.noEffectClicks)
        Drawn Shapes: \(shapesSummary.isEmpty ? "(none)" : shapesSummary)

        Tool Calls:
        \(toolsSummary.isEmpty ? "(none)" : toolsSummary)

        Post-Action AX/OCR Readback Excerpt:
        \(readbackSnippet)

        Agent Final Reply:
        \(trace.finalReply.isEmpty ? "(empty)" : String(trace.finalReply.prefix(1200)))

        Deterministic Checks:
        \(checksSummary)

        Classify root_cause as one of:
        - "none": task passed cleanly
        - "wrong_grounding": clicked wrong element / coordinates / no-effect clicks
        - "amnesia": forgot user instructions or prior screen context mid-task
        - "wrong_app": switched to or operated inside the wrong macOS application
        - "missing_verification": claimed success without checking or confirming actual on-screen outcome
        - "tool_error": tool execution failed
        - "timeout": did not finish within time budget
        - "other": any other failure reason

        Respond with ONLY valid JSON:
        {"pass": true/false, "root_cause": "<enum>", "summary": "<concise Chinese explanation under 80 chars>"}
        """
    }

    public static func parseJudgeResponse(_ text: String, model: String) -> EvalJudgeResult {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let jsonString: String
        if let start = trimmed.firstIndex(of: "{"), let end = trimmed.lastIndex(of: "}") , start <= end {
            jsonString = String(trimmed[start...end])
        } else {
            jsonString = trimmed
        }

        guard let data = jsonString.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return EvalJudgeResult(
                status: "error",
                passed: nil,
                rootCause: .other,
                summary: "无法解析裁判 JSON：\(trimmed.prefix(120))",
                model: model
            )
        }

        let passed: Bool
        if let b = obj["pass"] as? Bool {
            passed = b
        } else if let b = obj["passed"] as? Bool {
            passed = b
        } else if let n = obj["pass"] as? NSNumber {
            passed = n.boolValue
        } else {
            passed = false
        }

        let rootCauseRaw = obj["root_cause"] as? String
        let rootCause: EvalJudgeRootCause = passed ? .none : EvalJudgeRootCause.parse(rootCauseRaw)
        let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? (passed ? "通过 VLM 裁判" : "未通过 VLM 裁判")

        return EvalJudgeResult(
            status: "evaluated",
            passed: passed,
            rootCause: rootCause,
            summary: summary,
            model: model
        )
    }

    // MARK: - HTTP & Image helpers

    private func endpointAndHeaders() async throws -> (URL, [String: String]) {
        if let azureEp = config.azureEndpoint {
            let host = URL(string: azureEp)?.host ?? azureEp.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let url = URL(string: "https://\(host)/openai/v1/chat/completions") else {
                throw AuthError.invalidURL(azureEp)
            }
            var headers = try await auth.azureHeaders()
            headers["Content-Type"] = "application/json"
            return (url, headers)
        }
        if let key = config.openAIApiKey {
            guard let url = URL(string: "https://api.openai.com/v1/chat/completions") else {
                throw AuthError.invalidURL("https://api.openai.com/v1/chat/completions")
            }
            return (url, [
                "Authorization": "Bearer \(key)",
                "Content-Type": "application/json"
            ])
        }
        throw AuthError.missingCredentials
    }

    private func postJudgeRequest(
        url: URL,
        headers: [String: String],
        model: String,
        prompt: String,
        images: [(label: String, base64: String)]
    ) async throws -> (Data, Int) {
        var contentItems: [[String: Any]] = [
            ["type": "text", "text": prompt]
        ]
        for img in images {
            contentItems.append(["type": "text", "text": "[\(img.label)]"])
            contentItems.append([
                "type": "image_url",
                "image_url": [
                    "url": "data:image/jpeg;base64,\(img.base64)",
                    "detail": "low"
                ]
            ])
        }

        let bodyObj: [String: Any] = [
            "model": model,
            "max_completion_tokens": 300,
            "messages": [
                [
                    "role": "user",
                    "content": contentItems
                ]
            ]
        ]

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    private static func loadResizedJPEGBase64(at url: URL, maxWidth: CGFloat = 1024) -> String? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        let targetImage: CGImage
        if CGFloat(cgImage.width) > maxWidth {
            let scale = maxWidth / CGFloat(cgImage.width)
            let w = max(1, Int((CGFloat(cgImage.width) * scale).rounded()))
            let h = max(1, Int((CGFloat(cgImage.height) * scale).rounded()))
            if let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) {
                ctx.interpolationQuality = .high
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                targetImage = ctx.makeImage() ?? cgImage
            } else {
                targetImage = cgImage
            }
        } else {
            targetImage = cgImage
        }

        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.72]
        CGImageDestinationAddImage(dest, targetImage, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return (mutable as Data).base64EncodedString()
    }
}
