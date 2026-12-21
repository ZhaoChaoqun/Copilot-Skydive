import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Cloud VLM visual grounder (mirrors `src/copilot_skydive/grounding.py`).
///
/// Draws a crisp red 100px coordinate ruler grid onto the screenshot using CoreGraphics,
/// calls Azure OpenAI `/openai/v1/chat/completions` (or OpenAI fallback) with `detail: "high"`,
/// parses `{"x": <int>, "y": <int>}`, and optionally performs a 2.5x zoom crop around the
/// coarse point for sub-pixel button/cell precision while avoiding `excludeCoords`.
public final class CloudGrounder: @unchecked Sendable {
    public struct Result: Sendable {
        public let imagePoint: CGPoint
        public let deployment: String
        public let refined: Bool
    }

    private let config: EnvConfig
    private let auth: AuthProvider
    private let session: URLSession

    public init(config: EnvConfig = .shared, auth: AuthProvider? = nil, session: URLSession = .shared) {
        self.config = config
        self.auth = auth ?? AuthProvider(config: config)
        self.session = session
    }

    // MARK: - Deployment chain parsing

    /// Parses `SKYDIVE_GROUNDER` fallback chains (e.g. `"holo:...,chat:gpt-5.4,gpt-5.4-mini"`).
    /// Automatically skips `holo:` entries (Python/MLX local models) and strips `chat:` / `zoom:` prefixes.
    public static func resolveDeployments(from raw: String?) -> [String] {
        guard let raw else { return [] }
        var out: [String] = []
        for token in raw.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let lower = trimmed.lowercased()
            if lower == "none" || lower == "off" || lower.hasPrefix("holo:") {
                continue
            }
            let dep: String
            if lower.hasPrefix("chat:") {
                dep = String(trimmed.dropFirst("chat:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if lower.hasPrefix("zoom:") {
                dep = String(trimmed.dropFirst("zoom:".count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                dep = trimmed
            }
            if !dep.isEmpty && !out.contains(dep) {
                out.append(dep)
            }
        }
        return out
    }

    public var isConfigured: Bool {
        !Self.resolveDeployments(from: config.grounderDeployment).isEmpty
            && (config.azureEndpoint != nil || config.openAIApiKey != nil)
    }

    // MARK: - Ruler grid rendering & zoom crop math

    /// Renders a semi-transparent red pixel ruler grid every `step` pixels with readable
    /// numeric edge labels in top-left image coordinates.
    public static func drawRulerGrid(on image: CGImage, step: Int = 100) -> CGImage? {
        let w = image.width
        let h = image.height
        guard w > 0, h > 0, step >= 10 else { return nil }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else { return nil }

        // Draw base image upright in standard CG coordinates
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        // Flip Y axis so all grid lines and labels use top-left pixel coordinates (0, 0) -> (w, h)
        ctx.saveGState()
        ctx.translateBy(x: 0, y: CGFloat(h))
        ctx.scaleBy(x: 1.0, y: -1.0)

        ctx.setStrokeColor(CGColor(red: 1.0, green: 0.12, blue: 0.12, alpha: 0.52))
        ctx.setLineWidth(1.5)

        var x = step
        while x < w {
            ctx.move(to: CGPoint(x: CGFloat(x) + 0.5, y: 0))
            ctx.addLine(to: CGPoint(x: CGFloat(x) + 0.5, y: CGFloat(h)))
            x += step
        }
        var y = step
        while y < h {
            ctx.move(to: CGPoint(x: 0, y: CGFloat(y) + 0.5))
            ctx.addLine(to: CGPoint(x: CGFloat(w), y: CGFloat(y) + 0.5))
            y += step
        }
        ctx.strokePath()

        // Draw crisp coordinate labels at top & left edges
        let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = nsCtx

        let font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor(calibratedRed: 1.0, green: 0.22, blue: 0.22, alpha: 1.0)
        ]

        func drawLabel(_ text: String, at pt: CGPoint) {
            let s = NSAttributedString(string: text, attributes: attrs)
            let sz = s.size()
            let bg = CGRect(x: pt.x - 1, y: pt.y - 1, width: sz.width + 4, height: sz.height + 2)
            NSColor(calibratedWhite: 0.05, alpha: 0.68).setFill()
            NSBezierPath(roundedRect: bg, xRadius: 3, yRadius: 3).fill()
            s.draw(at: CGPoint(x: pt.x + 1, y: pt.y))
        }

        x = 0
        while x < w {
            drawLabel("\(x)", at: CGPoint(x: CGFloat(x) + 3, y: 3))
            x += step
        }
        y = step
        while y < h {
            drawLabel("\(y)", at: CGPoint(x: 3, y: CGFloat(y) + 3))
            y += step
        }

        NSGraphicsContext.restoreGraphicsState()
        ctx.restoreGState()
        return ctx.makeImage()
    }

    /// Computes the clamped top-left crop rectangle around `coarse` for 2.5x zoom refinement.
    public static func zoomCropRect(
        around coarse: CGPoint,
        imageSize: CGSize,
        cropSize: CGSize = CGSize(width: 480, height: 270)
    ) -> CGRect {
        let w = max(1, imageSize.width)
        let h = max(1, imageSize.height)
        let cw = min(w, cropSize.width)
        let ch = min(h, cropSize.height)
        let x0 = floor(min(max(coarse.x - cw / 2.0, 0), w - cw))
        let y0 = floor(min(max(coarse.y - ch / 2.0, 0), h - ch))
        return CGRect(x: x0, y: y0, width: cw, height: ch)
    }

    /// Maps coordinates from the zoomed crop back into full-frame image pixel coordinates.
    public static func mapZoomedPoint(_ zoomedPoint: CGPoint, cropRect: CGRect, zoom: CGFloat = 2.5) -> CGPoint {
        let z = max(0.1, zoom)
        let rx = round(cropRect.minX + zoomedPoint.x / z)
        let ry = round(cropRect.minY + zoomedPoint.y / z)
        return CGPoint(x: rx, y: ry)
    }

    /// Crops `cropRect` (top-left coordinates) from `image` and upscales it by `zoom`.
    public static func cropAndZoom(image: CGImage, cropRect: CGRect, zoom: CGFloat = 2.5) -> CGImage? {
        guard let cropped = image.cropping(to: cropRect) else { return nil }
        let zw = max(1, Int(round(CGFloat(cropped.width) * zoom)))
        let zh = max(1, Int(round(CGFloat(cropped.height) * zoom)))
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: zw,
            height: zh,
            bitsPerComponent: 8,
            bytesPerRow: zw * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: zw, height: zh))
        return ctx.makeImage()
    }

    // MARK: - Prompt & JSON response parsing

    public static func buildPrompt(
        target: String,
        width: Int,
        height: Int,
        isZoomCrop: Bool = false,
        excludeCoords: [CGPoint] = [],
        frontmostApp: String? = nil,
        activeWindowImageRect: CGRect? = nil
    ) -> String {
        let base: String
        if isZoomCrop {
            base = """
            This is a zoomed-in crop (\(width)x\(height) pixels) around the target UI element. \
            Red ruler grid lines are every 100 pixels with exact pixel numbers along the top (x) and left (y) edges. \
            Find the EXACT center of: \(target)
            """
        } else {
            base = """
            Find the exact clickable center of this UI element in the \(width)x\(height) screenshot: \(target)
            Red ruler grid lines are every 100 pixels with x labels on the top edge and y labels on the left edge (origin 0,0 at top-left). \
            Read the grid lines carefully and pay close attention to spatial words (left/right/top/bottom, mini calendar vs main grid, etc.).
            """
        }

        var contextLines: [String] = []
        let cleanApp = frontmostApp?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !cleanApp.isEmpty && cleanApp != "Unknown" {
            contextLines.append("Active frontmost app: \(cleanApp).")
        }
        if !isZoomCrop, let winRect = activeWindowImageRect, winRect.width >= 20, winRect.height >= 20 {
            let x0 = max(0, Int(floor(winRect.minX)))
            let y0 = max(0, Int(floor(winRect.minY)))
            let x1 = min(width, Int(ceil(winRect.maxX)))
            let y1 = min(height, Int(ceil(winRect.maxY)))
            contextLines.append("Active window region in screenshot pixels: x in [\(x0), \(x1)], y in [\(y0), \(y1)].")
        }
        if !isZoomCrop && !ElementGrounder.targetsSystemChrome(target) {
            if activeWindowImageRect == nil {
                contextLines.append(
                    "WARNING: No visible window for the active frontmost app was detected on this display. NEVER click icons in the macOS Dock along the screen edges (bottom, left, or right) as a substitute. If the target app interface is not visibly open in this screenshot, directly reply {\"found\": false}."
                )
            } else {
                contextLines.append(
                    "IMPORTANT: Unless the target explicitly asks for the macOS Dock, Desktop, Menu bar, or switching to another application, NEVER click icons in the macOS Dock along the screen edges (bottom, left, or right) — always look inside the active frontmost app window first. Note that UI labels may be in Chinese, English, or icon-only (for example, \"Calendar\" may match a \"Calendar\" button, a \"日历\" button, or a sidebar calendar icon inside the active app)."
                )
            }
        }
        if !excludeCoords.isEmpty {
            let pts = excludeCoords.map { "(\(Int(round($0.x))), \(Int(round($0.y))))" }.joined(separator: ", ")
            contextLines.append("CRITICAL: Previous clicks near \(pts) had NO effect or clicked the wrong app. Do NOT return a coordinate within 20px of those points — pick a different clickable spot for the target.")
        }

        let extra = contextLines.isEmpty ? "" : "\n" + contextLines.joined(separator: "\n")
        return base + extra + "\nReply with ONLY valid JSON: {\"x\": <int>, \"y\": <int>}. If truly not visible, reply {\"found\": false}."
    }

    /// Parses the first `{...}` JSON object in a VLM reply and extracts non-negative `(x, y)` coordinates.
    public static func parseCoordinates(from text: String) -> CGPoint? {
        guard let regex = try? NSRegularExpression(pattern: "\\{[^{}]*\\}"),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        let snippet = String(text[range])
        guard let data = snippet.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        if let found = obj["found"] as? Bool, !found {
            return nil
        }
        guard let xNum = obj["x"] as? NSNumber,
              let yNum = obj["y"] as? NSNumber else {
            return nil
        }
        let x = xNum.doubleValue
        let y = yNum.doubleValue
        guard x >= 0, y >= 0, x.isFinite, y.isFinite else { return nil }
        return CGPoint(x: round(x), y: round(y))
    }

    // MARK: - Live Azure / OpenAI VLM grounding

    public func locate(
        target: String,
        in image: CGImage,
        refine: Bool = false,
        excludeCoords: [CGPoint] = [],
        frontmostApp: String? = nil,
        activeWindowImageRect: CGRect? = nil,
        telemetry: TelemetryLogger = .shared,
        geometry: DisplayGeometry? = nil,
        activeWindowScreenRect: CGRect? = nil,
        dockCheck: (@Sendable (CGPoint) -> Bool)? = nil,
        groundScreenshot: String? = nil
    ) async -> Result? {
        let deployments = Self.resolveDeployments(from: config.grounderDeployment)
        guard !deployments.isEmpty else { return nil }

        let t0 = CFAbsoluteTimeGetCurrent()
        let activeWinKnown = (geometry != nil || activeWindowScreenRect != nil)
        for dep in deployments {
            do {
                guard let coarse = try await askVLM(
                    deployment: dep,
                    image: image,
                    target: target,
                    isZoomCrop: false,
                    excludeCoords: excludeCoords,
                    frontmostApp: frontmostApp,
                    activeWindowImageRect: activeWindowImageRect
                ) else {
                    let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                    telemetry.logGrounding(
                        target: target,
                        source: "cloud-vlm:\(dep)",
                        ms: ms,
                        ok: false,
                        activeWindow: activeWindowScreenRect,
                        activeWindowKnown: activeWinKnown,
                        screenshot: groundScreenshot,
                        escalate: refine,
                        error: "not_found"
                    )
                    continue
                }

                var finalPoint = coarse
                var didRefine = false
                var vlmCandidates: [[String: Any]] = [
                    [
                        "stage": "coarse",
                        "deployment": dep,
                        "img_x": Int(round(coarse.x)),
                        "img_y": Int(round(coarse.y))
                    ]
                ]

                if refine {
                    let cropRect = Self.zoomCropRect(
                        around: coarse,
                        imageSize: CGSize(width: image.width, height: image.height)
                    )
                    let zoom: CGFloat = 2.5
                    if let zoomed = Self.cropAndZoom(image: image, cropRect: cropRect, zoom: zoom) {
                        let cropExcludes = excludeCoords.compactMap { pt -> CGPoint? in
                            let cx = (pt.x - cropRect.minX) * zoom
                            let cy = (pt.y - cropRect.minY) * zoom
                            guard cx >= -20, cy >= -20,
                                  cx <= CGFloat(zoomed.width) + 20,
                                  cy <= CGFloat(zoomed.height) + 20 else { return nil }
                            return CGPoint(x: cx, y: cy)
                        }
                        if let fine = try? await askVLM(
                            deployment: dep,
                            image: zoomed,
                            target: target,
                            isZoomCrop: true,
                            excludeCoords: cropExcludes,
                            frontmostApp: frontmostApp,
                            activeWindowImageRect: nil
                        ) {
                            finalPoint = Self.mapZoomedPoint(fine, cropRect: cropRect, zoom: zoom)
                            didRefine = true
                            vlmCandidates.append([
                                "stage": "zoom_refine",
                                "deployment": dep,
                                "img_x": Int(round(finalPoint.x)),
                                "img_y": Int(round(finalPoint.y))
                            ])
                        }
                    }
                }

                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                let excludePayload = excludeCoords.map { ["x": Int(round($0.x)), "y": Int(round($0.y))] }
                let screenPt = geometry?.toScreen(imgX: finalPoint.x, imgY: finalPoint.y)
                let inDock: Bool? = screenPt.map { pt in
                    dockCheck?(pt) ?? ElementGrounder.isPointInLiveSystemDock(pt)
                }
                telemetry.logGrounding(
                    target: target,
                    source: didRefine ? "cloud-vlm-zoom:\(dep)" : "cloud-vlm:\(dep)",
                    ms: ms,
                    ok: true,
                    x: finalPoint.x,
                    y: finalPoint.y,
                    screenX: screenPt.map { Double($0.x) },
                    screenY: screenPt.map { Double($0.y) },
                    activeWindow: activeWindowScreenRect,
                    activeWindowKnown: activeWinKnown,
                    inDock: inDock,
                    screenshot: groundScreenshot,
                    escalate: refine,
                    imgX: finalPoint.x,
                    imgY: finalPoint.y,
                    candidates: vlmCandidates,
                    excludeCoords: excludePayload,
                    frontmostApp: frontmostApp
                )
                return Result(imagePoint: finalPoint, deployment: dep, refined: didRefine)
            } catch {
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                let excludePayload = excludeCoords.map { ["x": Int(round($0.x)), "y": Int(round($0.y))] }
                telemetry.logGrounding(
                    target: target,
                    source: "cloud-vlm:\(dep)",
                    ms: ms,
                    ok: false,
                    activeWindow: activeWindowScreenRect,
                    activeWindowKnown: activeWinKnown,
                    screenshot: groundScreenshot,
                    escalate: refine,
                    error: error.localizedDescription,
                    excludeCoords: excludePayload,
                    frontmostApp: frontmostApp
                )
                continue
            }
        }
        return nil
    }

    private func askVLM(
        deployment: String,
        image: CGImage,
        target: String,
        isZoomCrop: Bool,
        excludeCoords: [CGPoint],
        frontmostApp: String?,
        activeWindowImageRect: CGRect?
    ) async throws -> CGPoint? {
        let gridded = Self.drawRulerGrid(on: image, step: 100) ?? image
        guard let jpeg = Self.encodeJPEG(gridded, quality: 0.88) else { return nil }
        let b64 = jpeg.base64EncodedString()
        let prompt = Self.buildPrompt(
            target: target,
            width: gridded.width,
            height: gridded.height,
            isZoomCrop: isZoomCrop,
            excludeCoords: excludeCoords,
            frontmostApp: frontmostApp,
            activeWindowImageRect: activeWindowImageRect
        )

        let (url, headers) = try await endpointAndHeaders()
        let effort = config.grounderEffort.trimmingCharacters(in: .whitespacesAndNewlines)
        let includeEffort = !effort.isEmpty && effort.lowercased() != "default"

        let (data, status) = try await postChatCompletion(
            url: url,
            headers: headers,
            deployment: deployment,
            prompt: prompt,
            imageBase64: b64,
            reasoningEffort: includeEffort ? effort : nil
        )

        let finalData: Data
        if status == 400, includeEffort,
           let errText = String(data: data, encoding: .utf8),
           errText.localizedCaseInsensitiveContains("reasoning_effort") {
            let (retryData, retryStatus) = try await postChatCompletion(
                url: url,
                headers: headers,
                deployment: deployment,
                prompt: prompt,
                imageBase64: b64,
                reasoningEffort: nil
            )
            guard (200..<300).contains(retryStatus) else {
                let body = String(data: retryData, encoding: .utf8) ?? ""
                throw NSError(domain: "CopilotSkydive.CloudGrounder", code: retryStatus, userInfo: [
                    NSLocalizedDescriptionKey: "HTTP \(retryStatus): \(body.prefix(200))"
                ])
            }
            finalData = retryData
        } else if (200..<300).contains(status) {
            finalData = data
        } else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(domain: "CopilotSkydive.CloudGrounder", code: status, userInfo: [
                NSLocalizedDescriptionKey: "HTTP \(status): \(body.prefix(200))"
            ])
        }

        guard let obj = try JSONSerialization.jsonObject(with: finalData) as? [String: Any],
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else {
            return nil
        }
        return Self.parseCoordinates(from: content)
    }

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

    private func postChatCompletion(
        url: URL,
        headers: [String: String],
        deployment: String,
        prompt: String,
        imageBase64: String,
        reasoningEffort: String?
    ) async throws -> (Data, Int) {
        var payload: [String: Any] = [
            "model": deployment,
            "messages": [
                [
                    "role": "user",
                    "content": [
                        ["type": "text", "text": prompt],
                        [
                            "type": "image_url",
                            "image_url": [
                                "url": "data:image/jpeg;base64,\(imageBase64)",
                                "detail": "high"
                            ]
                        ]
                    ]
                ]
            ]
        ]
        if let reasoningEffort {
            payload["reasoning_effort"] = reasoningEffort
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 25
        for (k, v) in headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = try JSONSerialization.data(withJSONObject: payload, options: [])

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    public static func encodeJPEG(_ image: CGImage, quality: CGFloat = 0.88) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, image, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }
}
