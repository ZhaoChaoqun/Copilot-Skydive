import AppKit
import CoreGraphics
import Foundation

public struct GroundedPoint: Sendable {
    public let screenPoint: CGPoint
    public let bounds: CGRect?
    public let source: String
}

/// Multi-tier native macOS element grounder:
/// 1) Direct `#id` / `element_id` from `AXInspector`
/// 2) Exact / word-boundary / fuzzy + spatial-hint matching against `AXInspector` interactive controls
///    (with short-number false-positive protection & ambiguity guard)
/// 3) Hardware-accelerated Apple Vision OCR exact/word-boundary/fuzzy text match
/// 4) Cloud VLM visual fallback (`CloudGrounder`) with 100px red ruler grid & optional 2.5x zoom refine
public enum ElementGrounder {
    /// Pure AppKit screen geometry snapshot (bottom-left global origin) for deterministic Dock & multi-display math.
    public struct ScreenMetrics: Equatable, Sendable {
        public let frame: CGRect
        public let visibleFrame: CGRect

        public init(frame: CGRect, visibleFrame: CGRect) {
            self.frame = frame
            self.visibleFrame = visibleFrame
        }
    }

    public struct SpatialHints: Equatable, Sendable {
        public var left = false
        public var right = false
        public var top = false
        public var bottom = false
        public var wantButton = false
        public var wantInput = false

        public var hasDirectionalHint: Bool {
            left || right || top || bottom
        }

        public init(
            left: Bool = false,
            right: Bool = false,
            top: Bool = false,
            bottom: Bool = false,
            wantButton: Bool = false,
            wantInput: Bool = false
        ) {
            self.left = left
            self.right = right
            self.top = top
            self.bottom = bottom
            self.wantButton = wantButton
            self.wantInput = wantInput
        }
    }

    /// Returns `true` when `query` explicitly refers to macOS system chrome (Dock, Desktop, Menu bar, etc.)
    /// so window-preference bonuses/penalties and anti-Dock guards stay out of the way.
    public static func targetsSystemChrome(_ query: String) -> Bool {
        let q = query.lowercased()
        let chromeKeywords = [
            "dock", "程序坞", "desktop", "桌面", "menu bar", "menubar", "菜单栏",
            "status bar", "状态栏", "control center", "控制中心", "spotlight",
            "apple menu", "notification center", "通知中心"
        ]
        return chromeKeywords.contains { q.contains($0) }
    }

    /// Converts an AppKit screen-space rectangle (bottom-left origin relative to the primary display)
    /// into CoreGraphics global screen coordinates (top-left origin of the primary display).
    public static func appKitRectToCG(_ rect: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.minX,
            y: primaryScreenHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    /// Pure geometry check determining whether `screenPoint` (CoreGraphics top-left global coordinates)
    /// falls inside the macOS Dock region of a display given AppKit `NSScreen.frame` and `NSScreen.visibleFrame`.
    /// Supports bottom, left, and right Dock placements while excluding the top menu bar and normal window area.
    public static func isPointInSystemDock(
        _ screenPoint: CGPoint,
        screenFrame: CGRect,
        visibleFrame: CGRect,
        primaryScreenHeight: CGFloat? = nil
    ) -> Bool {
        guard screenFrame.width > 0, screenFrame.height > 0 else { return false }
        let refHeight = primaryScreenHeight ?? screenFrame.maxY
        let screenCG = appKitRectToCG(screenFrame, primaryScreenHeight: refHeight)
        let visibleCG = appKitRectToCG(visibleFrame, primaryScreenHeight: refHeight)

        // Point must belong to this display (inclusive of edges)
        guard screenPoint.x >= screenCG.minX,
              screenPoint.x <= screenCG.maxX,
              screenPoint.y >= screenCG.minY,
              screenPoint.y <= screenCG.maxY else {
            return false
        }

        let insetThreshold: CGFloat = 2.0
        let topInset = visibleCG.minY - screenCG.minY
        let bottomInset = screenCG.maxY - visibleCG.maxY
        let leftInset = visibleCG.minX - screenCG.minX
        let rightInset = screenCG.maxX - visibleCG.maxX

        // Top menu bar is NOT the Dock
        if topInset >= insetThreshold && screenPoint.y < visibleCG.minY {
            return false
        }
        // Bottom Dock
        if bottomInset >= insetThreshold && screenPoint.y >= visibleCG.maxY {
            return true
        }
        // Left Dock
        if leftInset >= insetThreshold && screenPoint.x < visibleCG.minX {
            return true
        }
        // Right Dock
        if rightInset >= insetThreshold && screenPoint.x >= visibleCG.maxX {
            return true
        }
        return false
    }

    /// Multi-display pure Dock check: selects the screen containing `screenPoint` (CG top-left coordinates)
    /// and checks whether the point lands inside that display's Dock strip.
    public static func isPointInSystemDock(
        _ screenPoint: CGPoint,
        screens: [ScreenMetrics]
    ) -> Bool {
        guard !screens.isEmpty else { return false }
        let primary = screens.first(where: { $0.frame.origin == .zero }) ?? screens[0]
        let primaryHeight = primary.frame.height
        for screen in screens {
            let screenCG = appKitRectToCG(screen.frame, primaryScreenHeight: primaryHeight)
            if screenPoint.x >= screenCG.minX,
               screenPoint.x <= screenCG.maxX,
               screenPoint.y >= screenCG.minY,
               screenPoint.y <= screenCG.maxY {
                return isPointInSystemDock(
                    screenPoint,
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    primaryScreenHeight: primaryHeight
                )
            }
        }
        return false
    }

    /// Live Dock check against all connected `NSScreen` displays (main-thread safe).
    public static func isPointInLiveSystemDock(_ screenPoint: CGPoint) -> Bool {
        let metrics: [ScreenMetrics] = DesktopActions.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        return isPointInSystemDock(screenPoint, screens: metrics)
    }

    /// Resolves the live CG-coordinate full bounds and visible bounds for the screen matching `displayRect`.
    public static func liveScreenCGMetrics(for displayRect: CGRect) -> (screenCG: CGRect, visibleCG: CGRect)? {
        let metrics: [ScreenMetrics] = DesktopActions.runOnMainSync {
            NSScreen.screens.map { ScreenMetrics(frame: $0.frame, visibleFrame: $0.visibleFrame) }
        }
        guard !metrics.isEmpty else { return nil }
        let primary = metrics.first(where: { $0.frame.origin == .zero }) ?? metrics[0]
        let primaryHeight = primary.frame.height
        let center = CGPoint(x: displayRect.midX, y: displayRect.midY)
        for s in metrics {
            let screenCG = appKitRectToCG(s.frame, primaryScreenHeight: primaryHeight)
            if screenCG.contains(center) || screenCG.intersection(displayRect).width >= 100 {
                let visibleCG = appKitRectToCG(s.visibleFrame, primaryScreenHeight: primaryHeight)
                return (screenCG, visibleCG)
            }
        }
        return nil
    }

    /// Maps a screen-space rectangle into clamped screenshot image pixel coordinates.
    public static func screenRectToImageRect(_ screenRect: CGRect, geometry: DisplayGeometry) -> CGRect? {
        let clipped = screenRect.intersection(geometry.screenRect)
        guard !clipped.isNull, clipped.width >= 20, clipped.height >= 20 else { return nil }
        let tl = geometry.toImage(screenX: clipped.minX, screenY: clipped.minY)
        let br = geometry.toImage(screenX: clipped.maxX, screenY: clipped.maxY)
        let x0 = max(0.0, min(Double(geometry.imageWidth), tl.x))
        let y0 = max(0.0, min(Double(geometry.imageHeight), tl.y))
        let x1 = max(x0, min(Double(geometry.imageWidth), br.x))
        let y1 = max(y0, min(Double(geometry.imageHeight), br.y))
        let rect = CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
        return (rect.width >= 20 && rect.height >= 20) ? rect : nil
    }

    public static func locate(
        target: String?,
        elementID: Int?,
        rawX: Double?,
        rawY: Double?,
        frame: CapturedFrame,
        pid: pid_t,
        frontmostAppName: String? = nil,
        escalate: Bool = false,
        excludeCoords: [CGPoint] = [],
        cloudGrounder: CloudGrounder? = nil,
        telemetry: TelemetryLogger = .shared,
        groundScreenshot: String? = nil,
        dockCheck: (@Sendable (CGPoint) -> Bool)? = nil
    ) async -> GroundedPoint? {
        let t0 = CFAbsoluteTimeGetCurrent()
        let checkDock: @Sendable (CGPoint) -> Bool = dockCheck ?? { isPointInLiveSystemDock($0) }
        let activeWindowScreenRect = AXInspector.shared.activeWindowFrame(pid: pid)

        // 0. Direct element_id or "#12" shorthand (unless explicitly escalating to visual VLM),
        // strictly gated by the frame's monotonic generation so stale IDs from pre-mutation frames are rejected.
        if !escalate, let id = elementID ?? parseHashID(target) {
            let expectedGen: UInt64? = frame.frameGeneration > 0 ? frame.frameGeneration : nil
            if let el = AXInspector.shared.cachedElement(byID: id, expectedGeneration: expectedGen) {
                let pt = CGPoint(x: el.frame.midX, y: el.frame.midY)
                let imgPt = frame.geometry.toImage(screenX: pt.x, screenY: pt.y)
                telemetry.logGrounding(
                    target: target ?? "#\(id)",
                    source: "ax:#\(id)",
                    ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                    ok: true,
                    x: imgPt.x,
                    y: imgPt.y,
                    screenX: pt.x,
                    screenY: pt.y,
                    activeWindow: activeWindowScreenRect,
                    activeWindowKnown: true,
                    inDock: checkDock(pt),
                    screenshot: groundScreenshot,
                    imgX: imgPt.x,
                    imgY: imgPt.y,
                    candidates: [[
                        "tier": "ax_cache",
                        "id": id,
                        "role": el.role,
                        "label": String(el.label.prefix(80)),
                        "x": Int(round(pt.x)),
                        "y": Int(round(pt.y))
                    ]],
                    frontmostApp: frontmostAppName
                )
                return GroundedPoint(screenPoint: pt, bounds: el.frame, source: "ax:#\(id)")
            }
        }

        // 1. Direct coordinates if provided without target
        if !escalate, let rx = rawX, let ry = rawY, (target == nil || target!.isEmpty) {
            let pt = frame.geometry.toScreen(imgX: rx, imgY: ry)
            telemetry.logGrounding(
                target: "coords",
                source: "coords",
                ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                ok: true,
                x: rx,
                y: ry,
                screenX: pt.x,
                screenY: pt.y,
                activeWindow: activeWindowScreenRect,
                activeWindowKnown: true,
                inDock: checkDock(pt),
                screenshot: groundScreenshot,
                imgX: rx,
                imgY: ry,
                frontmostApp: frontmostAppName
            )
            return GroundedPoint(screenPoint: pt, bounds: nil, source: "coords")
        }

        guard let query = target?.trimmingCharacters(in: .whitespacesAndNewlines), !query.isEmpty else {
            return nil
        }

        let resolvedAppName: String = {
            if let name = frontmostAppName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
            return AXInspector.shared.frontmostApp().name
        }()
        let activeWindowImgRect = activeWindowScreenRect.flatMap { screenRectToImageRect($0, geometry: frame.geometry) }

        // Escalated path: bypass local guesses and go directly to Cloud VLM with 2.5x zoom refine + excludeCoords
        if escalate, let cloud = cloudGrounder, cloud.isConfigured {
            if let vlm = await cloud.locate(
                target: query,
                in: frame.cgImage,
                refine: true,
                excludeCoords: excludeCoords,
                frontmostApp: resolvedAppName,
                activeWindowImageRect: activeWindowImgRect,
                telemetry: telemetry,
                geometry: frame.geometry,
                activeWindowScreenRect: activeWindowScreenRect,
                dockCheck: checkDock,
                groundScreenshot: groundScreenshot
            ) {
                let screenPt = frame.geometry.toScreen(imgX: vlm.imagePoint.x, imgY: vlm.imagePoint.y)
                let src = vlm.refined ? "cloud-vlm-zoom:\(vlm.deployment)" : "cloud-vlm:\(vlm.deployment)"
                return GroundedPoint(screenPoint: screenPt, bounds: nil, source: src)
            }
        }

        let needle = extractQuotedLabel(from: query) ?? stripHintWords(query)
        let hints = parseSpatialHints(query)
        let screenExcludes = excludeCoords.map { frame.geometry.toScreen(imgX: $0.x, imgY: $0.y) }

        // 2. AX tree match (run off MainActor/cooperative pool so Electron first-enable retry never stalls)
        let expectedGen: UInt64? = frame.frameGeneration > 0 ? frame.frameGeneration : nil
        let axElements: [UIElementInfo] = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: AXInspector.shared.inspectUI(
                    pid: pid,
                    displayRect: frame.geometry.screenRect,
                    frameGeneration: expectedGen
                ))
            }
        }
        let scoredAX = scoreAXElements(
            axElements,
            needle: needle,
            hints: hints,
            screenRect: frame.geometry.screenRect,
            excludeScreenPoints: screenExcludes
        )
        let axCandidateSummaries: [[String: Any]] = scoredAX.prefix(5).map { cand in
            let pt = CGPoint(x: cand.el.frame.midX, y: cand.el.frame.midY)
            return [
                "tier": "ax",
                "role": cand.el.role,
                "label": String(cand.el.label.prefix(80)),
                "score": (cand.score * 10.0).rounded() / 10.0,
                "x": Int(round(pt.x)),
                "y": Int(round(pt.y))
            ]
        }
        let excludePayload = excludeCoords.map { ["x": Int(round($0.x)), "y": Int(round($0.y))] }
        if let bestAX = pickUnambiguousAX(scoredAX, hints: hints) {
            let pt = CGPoint(x: bestAX.frame.midX, y: bestAX.frame.midY)
            let imgPt = frame.geometry.toImage(screenX: pt.x, screenY: pt.y)
            telemetry.logGrounding(
                target: query,
                source: "ax:\(bestAX.role)",
                ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                ok: true,
                x: imgPt.x,
                y: imgPt.y,
                screenX: pt.x,
                screenY: pt.y,
                activeWindow: activeWindowScreenRect,
                activeWindowKnown: true,
                inDock: checkDock(pt),
                screenshot: groundScreenshot,
                imgX: imgPt.x,
                imgY: imgPt.y,
                candidates: axCandidateSummaries,
                excludeCoords: excludePayload,
                frontmostApp: resolvedAppName
            )
            return GroundedPoint(
                screenPoint: pt,
                bounds: bestAX.frame,
                source: "ax:\(bestAX.role)"
            )
        }

        // 3. Apple Vision OCR match (Neural Engine accelerated, prioritizing active frontmost window)
        let ocrBlocks = await VisionOCR.recognize(in: frame.cgImage, fast: false)
        let scoredOCR = scoreOCRBlocks(
            ocrBlocks,
            needle: needle,
            hints: hints,
            geo: frame.geometry,
            excludeImagePoints: excludeCoords,
            activeWindowImageRect: activeWindowImgRect,
            fullQuery: query
        )
        let ocrCandidateSummaries: [[String: Any]] = scoredOCR.prefix(5).map { cand in
            [
                "tier": "ocr",
                "text": String(cand.block.text.prefix(80)),
                "score": (cand.score * 10.0).rounded() / 10.0,
                "img_x": Int(round(cand.block.center.x)),
                "img_y": Int(round(cand.block.center.y)),
                "dock_demoted": cand.dockDemoted
            ]
        }
        let dockDemotedList = scoredOCR.filter { $0.dockDemoted }
        let bestOCR = pickUnambiguousOCR(scoredOCR, hints: hints)
        if let dockDemotedCand = dockDemotedList.first {
            let dScreen = frame.geometry.toScreen(imgX: dockDemotedCand.block.center.x, imgY: dockDemotedCand.block.center.y)
            let chosenInActive = bestOCR.map { activeWindowImgRect?.contains($0.center) ?? false } ?? false
            telemetry.logDockIntercept(
                target: query,
                blockedCount: dockDemotedList.count,
                chosenInActiveWindow: chosenInActive,
                x: dScreen.x,
                y: dScreen.y,
                reason: "ocr_dock_strip_demoted",
                frontmostApp: resolvedAppName
            )
        }
        if let bestOCR {
            let screenPt = frame.geometry.toScreen(imgX: bestOCR.center.x, imgY: bestOCR.center.y)
            let tl = frame.geometry.toScreen(imgX: bestOCR.imageRect.minX, imgY: bestOCR.imageRect.minY)
            let br = frame.geometry.toScreen(imgX: bestOCR.imageRect.maxX, imgY: bestOCR.imageRect.maxY)
            let screenBounds = CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
            telemetry.logGrounding(
                target: query,
                source: "vision-ocr",
                ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                ok: true,
                x: bestOCR.center.x,
                y: bestOCR.center.y,
                screenX: screenPt.x,
                screenY: screenPt.y,
                activeWindow: activeWindowScreenRect,
                activeWindowKnown: true,
                inDock: checkDock(screenPt),
                screenshot: groundScreenshot,
                imgX: bestOCR.center.x,
                imgY: bestOCR.center.y,
                candidates: ocrCandidateSummaries,
                excludeCoords: excludePayload,
                frontmostApp: resolvedAppName,
                dockBlocked: !dockDemotedList.isEmpty
            )
            return GroundedPoint(screenPoint: screenPt, bounds: screenBounds, source: "vision-ocr")
        }

        // 4. Cloud VLM visual fallback (handles icons, ambiguous duplicates, short numbers, custom Electron widgets)
        if !escalate, let cloud = cloudGrounder, cloud.isConfigured {
            let useRefine = !excludeCoords.isEmpty
            if let vlm = await cloud.locate(
                target: query,
                in: frame.cgImage,
                refine: useRefine,
                excludeCoords: excludeCoords,
                frontmostApp: resolvedAppName,
                activeWindowImageRect: activeWindowImgRect,
                telemetry: telemetry,
                geometry: frame.geometry,
                activeWindowScreenRect: activeWindowScreenRect,
                dockCheck: checkDock,
                groundScreenshot: groundScreenshot
            ) {
                let screenPt = frame.geometry.toScreen(imgX: vlm.imagePoint.x, imgY: vlm.imagePoint.y)
                let src = vlm.refined ? "cloud-vlm-zoom:\(vlm.deployment)" : "cloud-vlm:\(vlm.deployment)"
                return GroundedPoint(screenPoint: screenPt, bounds: nil, source: src)
            }
        }

        // 5. Fallback to raw coordinates if model passed both target and x/y
        if let rx = rawX, let ry = rawY {
            let pt = frame.geometry.toScreen(imgX: rx, imgY: ry)
            telemetry.logGrounding(
                target: query,
                source: "coords-fallback",
                ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
                ok: true,
                x: rx,
                y: ry,
                screenX: pt.x,
                screenY: pt.y,
                activeWindow: activeWindowScreenRect,
                activeWindowKnown: true,
                inDock: checkDock(pt),
                screenshot: groundScreenshot,
                imgX: rx,
                imgY: ry,
                candidates: Array((axCandidateSummaries + ocrCandidateSummaries).prefix(5)),
                excludeCoords: excludePayload,
                frontmostApp: resolvedAppName
            )
            return GroundedPoint(screenPoint: pt, bounds: nil, source: "coords-fallback")
        }

        telemetry.logGrounding(
            target: query,
            source: "miss",
            ms: (CFAbsoluteTimeGetCurrent() - t0) * 1000.0,
            ok: false,
            activeWindow: activeWindowScreenRect,
            activeWindowKnown: true,
            screenshot: groundScreenshot,
            escalate: escalate,
            candidates: Array((axCandidateSummaries + ocrCandidateSummaries).prefix(5)),
            excludeCoords: excludePayload,
            frontmostApp: resolvedAppName
        )
        return nil
    }

    // MARK: - Query parsing & ranking

    public static func parseHashID(_ target: String?) -> Int? {
        guard let t = target?.trimmingCharacters(in: .whitespacesAndNewlines),
              t.hasPrefix("#"),
              let id = Int(t.dropFirst()) else { return nil }
        return id
    }

    public static func extractQuotedLabel(from query: String) -> String? {
        let pairs: [(Character, Character)] = [("\"", "\""), ("'", "'"), ("“", "”"), ("「", "」")]
        for (open, close) in pairs {
            if let s = query.firstIndex(of: open),
               let e = query[query.index(after: s)...].firstIndex(of: close) {
                let inner = String(query[query.index(after: s)..<e]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !inner.isEmpty { return inner }
            }
        }
        return nil
    }

    public static func parseSpatialHints(_ query: String) -> SpatialHints {
        let low = query.lowercased()
        var h = SpatialHints()
        h.left = low.contains("left") || query.contains("左")
        h.right = low.contains("right") || query.contains("右")
        h.top = low.contains("top") || query.contains("上") || query.contains("顶")
        h.bottom = low.contains("bottom") || query.contains("下") || query.contains("底")
        h.wantButton = low.contains("button") || low.contains("icon") || query.contains("按钮") || query.contains("图标")
        h.wantInput = low.contains("input") || low.contains("field") || low.contains("search") || query.contains("输入框") || query.contains("搜索")
        return h
    }

    private static func stripHintWords(_ query: String) -> String {
        let stop = ["the", "button", "icon", "field", "input", "tab", "link", "in", "on", "at", "top", "bottom", "left", "right", "bar", "sidebar", "mini", "按钮", "图标", "输入框"]
        let words = query.split(separator: " ").map(String.init).filter { !stop.contains($0.lowercased()) }
        return words.isEmpty ? query : words.joined(separator: " ")
    }

    /// Detects short ASCII/alphanumeric labels (<= 2 chars) or pure numeric tokens (e.g. `"2"`, `"23"`, `"15"`)
    /// that MUST NOT match via loose substring `.contains()` against longer numbers/timestamps like `"2026"` or `"12:00"`.
    public static func isShortOrNumeric(_ needle: String) -> Bool {
        let t = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return true }
        let isPureNumeric = t.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if isPureNumeric { return true }
        if t.count <= 2 { return true }
        return false
    }

    /// Checks whether `needle` appears in `haystack` on strict token boundaries
    /// (for pure digits, also rejects adjacency to `:`, `.`, `-`, `/` so `"2"`/`"23"` never hits `"12:00"` or `"2026-02-23"`).
    public static func containsWholeToken(_ needle: String, in haystack: String, strictNumericSeparators: Bool) -> Bool {
        guard !needle.isEmpty else { return false }
        var searchRange = haystack.startIndex..<haystack.endIndex
        while let match = haystack.range(of: needle, options: [], range: searchRange) {
            let leftOK: Bool = {
                guard match.lowerBound > haystack.startIndex else { return true }
                let prev = haystack[haystack.index(before: match.lowerBound)]
                return isTokenBoundaryChar(prev, strictNumericSeparators: strictNumericSeparators)
            }()
            let rightOK: Bool = {
                guard match.upperBound < haystack.endIndex else { return true }
                let next = haystack[match.upperBound]
                return isTokenBoundaryChar(next, strictNumericSeparators: strictNumericSeparators)
            }()
            if leftOK && rightOK { return true }
            searchRange = match.upperBound..<haystack.endIndex
        }
        return false
    }

    private static func isTokenBoundaryChar(_ ch: Character, strictNumericSeparators: Bool) -> Bool {
        if strictNumericSeparators && (ch == ":" || ch == "." || ch == "-" || ch == "/") {
            return false
        }
        for scalar in ch.unicodeScalars {
            // ASCII letters/digits attach tokens; CJK/punctuation/whitespace act as clean token boundaries
            if (scalar.value >= 48 && scalar.value <= 57) // 0-9
                || (scalar.value >= 65 && scalar.value <= 90) // A-Z
                || (scalar.value >= 97 && scalar.value <= 122) // a-z
                || scalar.value == 95 { // _
                return false
            }
        }
        return true
    }

    /// Scores a candidate label against `needle`, enforcing exact/word-boundary matching for short or numeric targets.
    public static func matchTextScore(candidate: String, needle: String) -> Double? {
        let cand = candidate.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let ndl = needle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !cand.isEmpty, !ndl.isEmpty else { return nil }

        if cand == ndl {
            return 100.0
        }

        let isPureNumeric = ndl.unicodeScalars.allSatisfy { CharacterSet.decimalDigits.contains($0) }
        if isShortOrNumeric(ndl) {
            if containsWholeToken(ndl, in: cand, strictNumericSeparators: isPureNumeric) {
                return 78.0 - min(22.0, Double(max(0, cand.count - ndl.count)) * 0.5)
            }
            return nil
        }

        if containsWholeToken(ndl, in: cand, strictNumericSeparators: false) {
            return 84.0 - min(20.0, Double(max(0, cand.count - ndl.count)) * 0.35)
        }
        if cand.contains(ndl) {
            return 70.0 - min(25.0, Double(max(0, cand.count - ndl.count)) * 0.4)
        }
        if ndl.contains(cand) && cand.count >= 3 {
            return 45.0
        }
        return nil
    }

    private static func isNearExcluded(_ point: CGPoint, excluded: [CGPoint], radius: CGFloat = 20.0) -> Bool {
        excluded.contains { hypot($0.x - point.x, $0.y - point.y) <= radius }
    }

    private static func scoreAXElements(
        _ elements: [UIElementInfo],
        needle: String,
        hints: SpatialHints,
        screenRect: CGRect,
        excludeScreenPoints: [CGPoint] = []
    ) -> [(el: UIElementInfo, score: Double)] {
        let trimmedNeedle = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNeedle.isEmpty else { return [] }

        var scored: [(el: UIElementInfo, score: Double)] = []
        for el in elements {
            let center = CGPoint(x: el.frame.midX, y: el.frame.midY)
            if isNearExcluded(center, excluded: excludeScreenPoints) { continue }

            let labelScore = matchTextScore(candidate: el.label, needle: trimmedNeedle)
            let valScore = el.value.isEmpty ? nil : matchTextScore(candidate: el.value, needle: trimmedNeedle).map { $0 * 0.65 }
            guard var score = [labelScore, valScore].compactMap({ $0 }).max() else {
                continue
            }

            // Role bonus
            if hints.wantButton && (el.role == "AXButton" || el.role == "AXMenuButton" || el.role == "AXToolbarButton") {
                score += 15.0
            }
            if hints.wantInput && (el.role == "AXTextField" || el.role == "AXTextArea" || el.role == "AXSearchField") {
                score += 20.0
            }
            if el.role == "AXButton" || el.role == "AXLink" || el.role == "AXTextField" || el.role == "AXTab" {
                score += 8.0
            }

            // Spatial hint bonus
            let nx = (el.frame.midX - screenRect.minX) / max(1.0, screenRect.width)
            let ny = (el.frame.midY - screenRect.minY) / max(1.0, screenRect.height)
            if hints.left { score += (1.0 - nx) * 18.0 }
            if hints.right { score += nx * 18.0 }
            if hints.top { score += (1.0 - ny) * 18.0 }
            if hints.bottom { score += ny * 18.0 }

            scored.append((el, score))
        }

        scored.sort { $0.score > $1.score }
        return scored
    }

    private static func pickUnambiguousAX(
        _ scored: [(el: UIElementInfo, score: Double)],
        hints: SpatialHints,
        ambiguityMargin: Double = 8.0
    ) -> UIElementInfo? {
        guard let best = scored.first else { return nil }
        if !hints.hasDirectionalHint {
            let bestPt = CGPoint(x: best.el.frame.midX, y: best.el.frame.midY)
            if let distinctRunnerUp = scored.dropFirst().first(where: { cand in
                hypot(cand.el.frame.midX - bestPt.x, cand.el.frame.midY - bestPt.y) > 24.0
            }) {
                if (best.score - distinctRunnerUp.score) < ambiguityMargin {
                    return nil
                }
            }
        }
        return best.el
    }

    public static func rankAXElements(
        _ elements: [UIElementInfo],
        needle: String,
        fullQuery: String,
        hints: SpatialHints,
        screenRect: CGRect,
        excludeScreenPoints: [CGPoint] = [],
        ambiguityMargin: Double = 8.0
    ) -> UIElementInfo? {
        let scored = scoreAXElements(
            elements,
            needle: needle,
            hints: hints,
            screenRect: screenRect,
            excludeScreenPoints: excludeScreenPoints
        )
        return pickUnambiguousAX(scored, hints: hints, ambiguityMargin: ambiguityMargin)
    }

    private static func scoreOCRBlocks(
        _ blocks: [OCRBlock],
        needle: String,
        hints: SpatialHints,
        geo: DisplayGeometry,
        excludeImagePoints: [CGPoint] = [],
        activeWindowImageRect: CGRect? = nil,
        fullQuery: String = ""
    ) -> [(block: OCRBlock, score: Double, dockDemoted: Bool)] {
        let trimmedNeedle = needle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedNeedle.isEmpty else { return [] }

        let preferActiveWindow = activeWindowImageRect != nil
            && !targetsSystemChrome(fullQuery.isEmpty ? trimmedNeedle : fullQuery)

        var scored: [(block: OCRBlock, score: Double, dockDemoted: Bool)] = []
        for b in blocks {
            if isNearExcluded(b.center, excluded: excludeImagePoints) { continue }
            guard var score = matchTextScore(candidate: b.text, needle: trimmedNeedle) else {
                continue
            }

            let nx = b.center.x / Double(max(1, geo.imageWidth))
            let ny = b.center.y / Double(max(1, geo.imageHeight))
            if hints.left { score += (1.0 - nx) * 18.0 }
            if hints.right { score += nx * 18.0 }
            if hints.top { score += (1.0 - ny) * 18.0 }
            if hints.bottom { score += ny * 18.0 }

            var dockDemoted = false
            if preferActiveWindow, let winRect = activeWindowImageRect {
                if winRect.contains(b.center) {
                    score += 14.0
                } else {
                    // Demote text outside the active window, especially along the bottom macOS Dock strip
                    if ny > 0.88 {
                        score -= 28.0
                        dockDemoted = true
                    } else {
                        score -= 20.0
                    }
                }
            }

            scored.append((b, score, dockDemoted))
        }

        scored.sort { $0.score > $1.score }
        return scored
    }

    private static func pickUnambiguousOCR(
        _ scored: [(block: OCRBlock, score: Double, dockDemoted: Bool)],
        hints: SpatialHints,
        ambiguityMargin: Double = 8.0
    ) -> OCRBlock? {
        guard let best = scored.first else { return nil }
        if !hints.hasDirectionalHint {
            if let distinctRunnerUp = scored.dropFirst().first(where: { cand in
                hypot(cand.block.center.x - best.block.center.x, cand.block.center.y - best.block.center.y) > 24.0
            }) {
                if (best.score - distinctRunnerUp.score) < ambiguityMargin {
                    return nil
                }
            }
        }
        return best.block
    }

    public static func rankOCRBlocks(
        _ blocks: [OCRBlock],
        needle: String,
        hints: SpatialHints,
        geo: DisplayGeometry,
        excludeImagePoints: [CGPoint] = [],
        ambiguityMargin: Double = 8.0,
        activeWindowImageRect: CGRect? = nil,
        fullQuery: String = ""
    ) -> OCRBlock? {
        let scored = scoreOCRBlocks(
            blocks,
            needle: needle,
            hints: hints,
            geo: geo,
            excludeImagePoints: excludeImagePoints,
            activeWindowImageRect: activeWindowImageRect,
            fullQuery: fullQuery
        )
        return pickUnambiguousOCR(scored, hints: hints, ambiguityMargin: ambiguityMargin)
    }
}
