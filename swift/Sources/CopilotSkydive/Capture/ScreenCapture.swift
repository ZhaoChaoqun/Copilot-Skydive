import AppKit
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

public struct DisplayGeometry: Sendable {
    public let displayID: CGDirectDisplayID
    public let originX: Double
    public let originY: Double
    public let screenWidth: Double
    public let screenHeight: Double
    public let imageWidth: Int
    public let imageHeight: Int
    public let backingScaleFactor: Double

    public init(
        displayID: CGDirectDisplayID,
        originX: Double,
        originY: Double,
        screenWidth: Double,
        screenHeight: Double,
        imageWidth: Int,
        imageHeight: Int,
        backingScaleFactor: Double = 1.0
    ) {
        self.displayID = displayID
        self.originX = originX
        self.originY = originY
        self.screenWidth = screenWidth
        self.screenHeight = screenHeight
        self.imageWidth = imageWidth
        self.imageHeight = imageHeight
        self.backingScaleFactor = max(1.0, backingScaleFactor)
    }

    public func toScreen(imgX: Double, imgY: Double) -> CGPoint {
        let sx = originX + (imgX / Double(max(1, imageWidth))) * screenWidth
        let sy = originY + (imgY / Double(max(1, imageHeight))) * screenHeight
        return CGPoint(x: sx, y: sy)
    }

    public func toImage(screenX: Double, screenY: Double) -> CGPoint {
        let ix = ((screenX - originX) / max(1.0, screenWidth)) * Double(imageWidth)
        let iy = ((screenY - originY) / max(1.0, screenHeight)) * Double(imageHeight)
        return CGPoint(x: ix, y: iy)
    }

    /// Projects a global CoreGraphics top-left screen rect onto this display's picture-pixel space.
    /// Returns `nil` when the rect does not intersect this display (e.g., on another monitor).
    public func projectToImageRect(_ cgRect: CGRect) -> CGRect? {
        guard !cgRect.isNull, !cgRect.isEmpty, imageWidth > 0, imageHeight > 0 else { return nil }
        let displayRect = CGRect(x: originX, y: originY, width: screenWidth, height: screenHeight)
        let clipped = cgRect.intersection(displayRect)
        guard !clipped.isNull, clipped.width > 0.5, clipped.height > 0.5 else { return nil }

        let topLeft = toImage(screenX: Double(clipped.minX), screenY: Double(clipped.minY))
        let bottomRight = toImage(screenX: Double(clipped.maxX), screenY: Double(clipped.maxY))
        let maxW = CGFloat(imageWidth)
        let maxH = CGFloat(imageHeight)
        let x1 = min(maxW, max(0, topLeft.x))
        let y1 = min(maxH, max(0, topLeft.y))
        let x2 = min(maxW, max(x1, bottomRight.x))
        let y2 = min(maxH, max(y1, bottomRight.y))
        guard x2 - x1 > 0.5, y2 - y1 > 0.5 else { return nil }
        return CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
    }

    public var backingWidth: Double {
        screenWidth * backingScaleFactor
    }

    public var backingHeight: Double {
        screenHeight * backingScaleFactor
    }

    public func toBackingPixels(screenX: Double, screenY: Double) -> CGPoint {
        CGPoint(
            x: (screenX - originX) * backingScaleFactor,
            y: (screenY - originY) * backingScaleFactor
        )
    }

    public func backingToScreen(pixelX: Double, pixelY: Double) -> CGPoint {
        CGPoint(
            x: originX + pixelX / backingScaleFactor,
            y: originY + pixelY / backingScaleFactor
        )
    }

    public var screenRect: CGRect {
        CGRect(x: originX, y: originY, width: screenWidth, height: screenHeight)
    }
}

public enum CaptureQualityMode: Equatable, Sendable {
    case standard
    case highDetail
    case custom(maxWidth: Int, jpegQuality: CGFloat)

    public var maxWidth: Int {
        switch self {
        case .standard: return ScreenCaptureManager.defaultMaxWidth
        case .highDetail: return ScreenCaptureManager.highDetailMaxWidth
        case .custom(let w, _): return max(320, w)
        }
    }

    public var jpegQuality: CGFloat {
        switch self {
        case .standard: return 0.65
        case .highDetail: return 0.82
        case .custom(_, let q): return min(1.0, max(0.3, q))
        }
    }
}

public struct CapturedFrame: @unchecked Sendable {
    public let cgImage: CGImage
    public let jpegData: Data
    public let geometry: DisplayGeometry
    public let thumbnail: [UInt8]
    public let capturedAt: CFAbsoluteTime
    public let frameGeneration: UInt64
    public let activeWindowID: CGWindowID?
    public let activeAppPID: pid_t?
    public let windowFrame: CGRect?
    public let backdropCGImage: CGImage?

    public init(
        cgImage: CGImage,
        jpegData: Data,
        geometry: DisplayGeometry,
        thumbnail: [UInt8],
        capturedAt: CFAbsoluteTime,
        frameGeneration: UInt64 = 0,
        activeWindowID: CGWindowID? = nil,
        activeAppPID: pid_t? = nil,
        windowFrame: CGRect? = nil,
        backdropCGImage: CGImage? = nil
    ) {
        self.cgImage = cgImage
        self.jpegData = jpegData
        self.geometry = geometry
        self.thumbnail = thumbnail
        self.capturedAt = capturedAt
        self.frameGeneration = frameGeneration
        self.activeWindowID = activeWindowID
        self.activeAppPID = activeAppPID
        self.windowFrame = windowFrame
        self.backdropCGImage = backdropCGImage
    }

    public func withContext(
        frameGeneration: UInt64? = nil,
        activeWindowID: CGWindowID? = nil,
        activeAppPID: pid_t? = nil,
        windowFrame: CGRect? = nil
    ) -> CapturedFrame {
        CapturedFrame(
            cgImage: cgImage,
            jpegData: jpegData,
            geometry: geometry,
            thumbnail: thumbnail,
            capturedAt: capturedAt,
            frameGeneration: frameGeneration ?? self.frameGeneration,
            activeWindowID: activeWindowID ?? self.activeWindowID,
            activeAppPID: activeAppPID ?? self.activeAppPID,
            windowFrame: windowFrame ?? self.windowFrame,
            backdropCGImage: backdropCGImage
        )
    }
}

/// Reusable thread-safe cache for per-display `SCContentFilter` entries, automatically invalidated
/// whenever `NSApplication.didChangeScreenParametersNotification` fires or the target display changes.
/// Eliminates the 35–90 ms `SCShareableContent` full-desktop XPC scan on every screenshot.
public final class DisplayContentFilterCache<Entry>: @unchecked Sendable {
    private let lock = NSLock()
    private let notificationCenter: NotificationCenter
    private var screenObserver: NSObjectProtocol?
    private var cachedDisplayID: CGDirectDisplayID = 0
    private var cachedEntry: Entry?
    private var cachedExcludedSelf: Bool = false

    public init(notificationCenter: NotificationCenter = .default) {
        self.notificationCenter = notificationCenter
        self.screenObserver = notificationCenter.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.invalidate()
        }
    }

    deinit {
        if let observer = screenObserver {
            notificationCenter.removeObserver(observer)
        }
    }

    /// Returns the cached entry only when it matches `displayID` and excludes our own process.
    public func entry(for displayID: CGDirectDisplayID) -> Entry? {
        lock.withLock {
            guard cachedDisplayID == displayID, cachedExcludedSelf, let entry = cachedEntry else {
                return nil
            }
            return entry
        }
    }

    /// Stores `entry` for `displayID`, replacing any prior display's entry.
    public func store(_ entry: Entry, for displayID: CGDirectDisplayID, excludedSelf: Bool) {
        lock.withLock {
            cachedDisplayID = displayID
            cachedEntry = entry
            cachedExcludedSelf = excludedSelf
        }
    }

    /// Clears the cached filter so the next capture rebuilds it via `SCShareableContent`.
    public func invalidate() {
        lock.withLock {
            cachedDisplayID = 0
            cachedEntry = nil
            cachedExcludedSelf = false
        }
    }

    public var currentCachedDisplayID: CGDirectDisplayID? {
        lock.withLock {
            cachedEntry != nil ? cachedDisplayID : nil
        }
    }

    /// Returns a cached entry for `displayID` when valid, or runs `build()` once and caches it.
    public func getOrBuild(
        for displayID: CGDirectDisplayID,
        build: () async throws -> (entry: Entry, excludedSelf: Bool)
    ) async throws -> (entry: Entry, excludedSelf: Bool, fromCache: Bool) {
        if let hit = entry(for: displayID) {
            return (hit, true, true)
        }
        let built = try await build()
        store(built.entry, for: displayID, excludedSelf: built.excludedSelf)
        return (built.entry, built.excludedSelf, false)
    }
}

/// High-performance native macOS screen capture powered by `ScreenCaptureKit`.
/// Maintains a 15 fps persistent `SCStream` hot-frame cache (excluding our own app windows)
/// and caches `SCContentFilter` per display for near-zero-latency captures, with instant
/// `SCScreenshotManager` fallback and on-demand 1600px high-detail inspection mode.
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let shared = ScreenCaptureManager()

    public static let defaultMaxWidth: Int = 1280
    public static let highDetailMaxWidth: Int = 1600
    public static let defaultStreamFrameRate: Int = 15

    private struct CachedDisplayFilter: @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let filter: SCContentFilter
        let logicalWidth: Int
        let logicalHeight: Int
        let excludedSelf: Bool
    }

    private let maxSendWidth: Int = ScreenCaptureManager.defaultMaxWidth
    private let jpegQuality: CGFloat = 0.65
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let streamQueue = DispatchQueue(label: "com.copilot.skydive.sck", qos: .userInteractive)
    private let lock = NSLock()
    private let contentFilterCache = DisplayContentFilterCache<CachedDisplayFilter>()

    private var stream: SCStream?
    private var streamDisplayID: CGDirectDisplayID = 0
    private var streamPixelWidth: Int = 0
    private var streamExcludedSelf: Bool = false
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestTimestamp: CFAbsoluteTime = 0
    private var latestGeometry: DisplayGeometry?

    private override init() {
        super.init()
    }

    /// Target frame rate for the persistent `SCStream` (15 fps).
    public var currentDesiredFrameRate: Int {
        Self.defaultStreamFrameRate
    }

    /// Invalidates the cached `SCContentFilter` (normally triggered automatically on display change).
    public func invalidateContentFilterCache() {
        contentFilterCache.invalidate()
    }

    /// Returns `true` only when an existing persistent `SCStream` matches `targetDisplayID` AND
    /// was created with our own process excluded from capture (`streamExcludedSelf == true`).
    /// Prevents first-frame self-occlusion when `ensureStream()` ran before our floating panel existed.
    public static func shouldReuseStream(
        hasStream: Bool,
        streamDisplayID: CGDirectDisplayID,
        targetDisplayID: CGDirectDisplayID,
        streamExcludedSelf: Bool
    ) -> Bool {
        hasStream && streamDisplayID == targetDisplayID && streamExcludedSelf
    }

    /// Computes crisp capture pixel dimensions honoring both logical display size and Retina backing scale,
    /// capping at `targetMaxWidth` without upscaling low-DPI displays.
    public static func computeCapturePixelSize(
        logicalWidth: Int,
        logicalHeight: Int,
        backingScale: Double,
        targetMaxWidth: Int
    ) -> (width: Int, height: Int) {
        let clampedScale = max(1.0, backingScale)
        let physicalW = max(1.0, Double(logicalWidth) * clampedScale)
        let physicalH = max(1.0, Double(logicalHeight) * clampedScale)
        let cappedMaxW = max(320.0, Double(targetMaxWidth))
        let outW = min(cappedMaxW, physicalW)
        let ratio = outW / physicalW
        let outH = max(1.0, round(physicalH * ratio))
        return (max(1, Int(round(outW))), Int(outH))
    }

    /// Resolves the `NSScreen.backingScaleFactor` for a given `CGDirectDisplayID`.
    public static func backingScaleFactor(for displayID: CGDirectDisplayID) -> Double {
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
               CGDirectDisplayID(num.uint32Value) == displayID {
                return max(1.0, Double(screen.backingScaleFactor))
            }
        }
        return max(1.0, Double(NSScreen.main?.backingScaleFactor ?? 1.0))
    }

    // MARK: - Display helpers

    public func activeDisplayBounds() -> (displayID: CGDirectDisplayID, rect: CGRect) {
        let cursor = CGEvent(source: nil)?.location ?? .zero
        var count: UInt32 = 0
        var displayID: CGDirectDisplayID = CGMainDisplayID()
        if CGGetDisplaysWithPoint(cursor, 1, &displayID, &count) != .success || count == 0 {
            displayID = CGMainDisplayID()
        }
        let bounds = CGDisplayBounds(displayID)
        return (displayID, bounds)
    }

    public func warmUp() {
        Task {
            _ = try? await ensureStream(for: activeDisplayBounds().displayID)
        }
    }

    public func stopStream() {
        lock.lock()
        let active = stream
        stream = nil
        streamDisplayID = 0
        streamPixelWidth = 0
        streamExcludedSelf = false
        latestPixelBuffer = nil
        lock.unlock()
        if let active {
            Task { try? await active.stopCapture() }
        }
    }

    // MARK: - Capture

    public func captureFrame(
        fresh: Bool = false,
        maxWidth: Int? = nil,
        mode: CaptureQualityMode = .standard,
        jpegQuality: CGFloat? = nil,
        roiScreenRect: CGRect? = nil,
        targetDisplayID: CGDirectDisplayID? = nil,
        encodeJPEG: Bool = true
    ) async throws -> CapturedFrame {
        let displayID: CGDirectDisplayID
        let bounds: CGRect
        if let explicitID = targetDisplayID, explicitID != 0 {
            let explicitBounds = CGDisplayBounds(explicitID)
            if explicitBounds.width > 0 && explicitBounds.height > 0 {
                displayID = explicitID
                bounds = explicitBounds
            } else {
                (displayID, bounds) = activeDisplayBounds()
            }
        } else {
            (displayID, bounds) = activeDisplayBounds()
        }
        let targetW = max(320, maxWidth ?? mode.maxWidth)
        let effectiveQuality: CGFloat = jpegQuality ?? (
            (targetW >= Self.highDetailMaxWidth)
                ? max(mode.jpegQuality, 0.82)
                : mode.jpegQuality
        )
        let backingScale = Self.backingScaleFactor(for: displayID)

        // Fast path: hot SCStream frame (< 0.45s old) ONLY when fresh is not forced,
        // no ROI crop is requested, the stream excluded our own process, and the hot ring
        // resolution is already sufficient for `targetW` (never downscale 1600px requests to 1280px).
        if !fresh && roiScreenRect == nil {
            _ = try? await ensureStream(for: displayID)
            let (pb, ts, dispMatch, ringWidth, excludedSelf) = lock.withLock {
                (latestPixelBuffer, latestTimestamp, streamDisplayID == displayID, streamPixelWidth, streamExcludedSelf)
            }

            let minRequiredWidth = min(targetW, max(1, Int(round(bounds.width * backingScale))))
            if dispMatch, excludedSelf, ringWidth >= minRequiredWidth, let pb, (CFAbsoluteTimeGetCurrent() - ts) < 0.45 {
                if let rawCG = makeCGImage(from: pb) {
                    return try buildCapturedFrame(
                        rawImage: rawCG,
                        displayID: displayID,
                        bounds: bounds,
                        backingScale: backingScale,
                        maxWidth: targetW,
                        jpegQuality: effectiveQuality,
                        encodeJPEG: encodeJPEG
                    )
                }
            }
        }

        // On-demand crisp capture via SCScreenshotManager using cached per-display SCContentFilter
        // (avoids 35–90 ms SCShareableContent full-desktop XPC scan on every capture).
        let cgImage = try await captureRawScreenshot(
            displayID: displayID,
            backingScale: backingScale,
            targetWidth: targetW,
            captureNativeResolution: roiScreenRect != nil
        )
        let fullFrame = try buildCapturedFrame(
            rawImage: cgImage,
            displayID: displayID,
            bounds: bounds,
            backingScale: backingScale,
            maxWidth: roiScreenRect != nil ? cgImage.width : targetW,
            jpegQuality: effectiveQuality,
            encodeJPEG: roiScreenRect != nil ? false : encodeJPEG
        )
        if let roi = roiScreenRect {
            return try Self.cropFrame(
                fullFrame,
                roiScreenRect: roi,
                maxWidth: targetW,
                jpegQuality: effectiveQuality,
                encodeJPEG: encodeJPEG
            )
        }
        return fullFrame
    }

    /// Captures a frame and renders the red crosshair directly on the resized `CGImage` before
    /// encoding JPEG ONCE (zero JPEG encode -> decode -> re-encode round-trip).
    /// Returns both the clean `CapturedFrame` (with unmutated `cgImage`) and the annotated JPEG bytes.
    public func captureAnnotatedFrame(
        screenPoint: CGPoint,
        fresh: Bool = true,
        maxWidth: Int? = nil,
        mode: CaptureQualityMode = .standard,
        jpegQuality: CGFloat? = nil
    ) async throws -> (frame: CapturedFrame, annotatedJPEG: Data) {
        let (displayID, bounds) = activeDisplayBounds()
        let targetW = max(320, maxWidth ?? mode.maxWidth)
        let effectiveQuality: CGFloat = jpegQuality ?? max(mode.jpegQuality, 0.78)
        let backingScale = Self.backingScaleFactor(for: displayID)

        if !fresh {
            _ = try? await ensureStream(for: displayID)
            let (pb, ts, dispMatch, ringWidth, excludedSelf) = lock.withLock {
                (latestPixelBuffer, latestTimestamp, streamDisplayID == displayID, streamPixelWidth, streamExcludedSelf)
            }
            let minRequiredWidth = min(targetW, max(1, Int(round(bounds.width * backingScale))))
            if dispMatch, excludedSelf, ringWidth >= minRequiredWidth, let pb, (CFAbsoluteTimeGetCurrent() - ts) < 0.45,
               let rawCG = makeCGImage(from: pb) {
                return try buildAnnotatedFrameSinglePass(
                    rawImage: rawCG,
                    displayID: displayID,
                    bounds: bounds,
                    backingScale: backingScale,
                    maxWidth: targetW,
                    jpegQuality: effectiveQuality,
                    screenPoint: screenPoint
                )
            }
        }

        let rawCG = try await captureRawScreenshot(
            displayID: displayID,
            backingScale: backingScale,
            targetWidth: targetW,
            captureNativeResolution: false
        )
        return try buildAnnotatedFrameSinglePass(
            rawImage: rawCG,
            displayID: displayID,
            bounds: bounds,
            backingScale: backingScale,
            maxWidth: targetW,
            jpegQuality: effectiveQuality,
            screenPoint: screenPoint
        )
    }

    /// Fused single-encode helper usable both live and in offline tests:
    /// scales `rawImage` (if needed), computes the luma thumbnail, draws the red crosshair directly
    /// onto an outbound copy of the `CGImage`, and encodes JPEG ONCE (leaving `frame.cgImage` unmutated).
    public func buildAnnotatedFrameSinglePass(
        rawImage: CGImage,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        backingScale: Double = 1.0,
        maxWidth: Int = ScreenCaptureManager.defaultMaxWidth,
        jpegQuality: CGFloat = 0.78,
        screenPoint: CGPoint,
        captureWindowContext: Bool = true
    ) throws -> (frame: CapturedFrame, annotatedJPEG: Data) {
        let finalImg: CGImage
        if rawImage.width > maxWidth {
            let newH = max(1, Int(round(Double(rawImage.height) * Double(maxWidth) / Double(rawImage.width))))
            finalImg = resizeCGImage(rawImage, width: maxWidth, height: newH) ?? rawImage
        } else {
            finalImg = rawImage
        }

        let thumb = makeLumaThumbnail(finalImg, w: 32, h: 20)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: bounds.origin.x,
            originY: bounds.origin.y,
            screenWidth: bounds.size.width,
            screenHeight: bounds.size.height,
            imageWidth: finalImg.width,
            imageHeight: finalImg.height,
            backingScaleFactor: backingScale
        )
        let imagePoint = geo.toImage(
            screenX: Double(screenPoint.x),
            screenY: Double(screenPoint.y)
        )
        guard let annotatedJPEG = PointerMarkerAnnotator.annotateAndEncodeSinglePass(
            cgImage: finalImg,
            imagePoint: imagePoint,
            maxWidth: nil,
            jpegQuality: jpegQuality
        ) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -4, userInfo: [
                NSLocalizedDescriptionKey: "Single-pass crosshair JPEG encoding failed"
            ])
        }

        let winSnap = captureWindowContext ? ActionGate.captureActiveWindowSnapshot() : nil
        let frame = CapturedFrame(
            cgImage: finalImg,
            jpegData: annotatedJPEG,
            geometry: geo,
            thumbnail: thumb,
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: captureWindowContext ? ActionGate.shared.currentGeneration : 0,
            activeWindowID: winSnap?.windowID,
            activeAppPID: winSnap?.pid,
            windowFrame: winSnap?.frame
        )
        return (frame, annotatedJPEG)
    }

    private func resolveContentFilter(for displayID: CGDirectDisplayID) async throws -> (entry: CachedDisplayFilter, fromCache: Bool) {
        let resolved = try await contentFilterCache.getOrBuild(for: displayID) {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
                throw NSError(domain: "CopilotSkydive.Capture", code: -1, userInfo: [
                    NSLocalizedDescriptionKey: "未找到可截取的显示器"
                ])
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { $0.processID == myPID }
            let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])
            let entry = CachedDisplayFilter(
                displayID: scDisplay.displayID,
                filter: filter,
                logicalWidth: scDisplay.width,
                logicalHeight: scDisplay.height,
                excludedSelf: !excludedApps.isEmpty
            )
            return (entry: entry, excludedSelf: entry.excludedSelf)
        }
        return (resolved.entry, resolved.fromCache)
    }

    private func makeScreenshotConfig(
        logicalWidth: Int,
        logicalHeight: Int,
        backingScale: Double,
        targetWidth: Int,
        captureNativeResolution: Bool
    ) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        if captureNativeResolution {
            cfg.width = max(1, Int(round(Double(logicalWidth) * backingScale)))
            cfg.height = max(1, Int(round(Double(logicalHeight) * backingScale)))
        } else {
            let pixelSize = Self.computeCapturePixelSize(
                logicalWidth: logicalWidth,
                logicalHeight: logicalHeight,
                backingScale: backingScale,
                targetMaxWidth: targetWidth
            )
            cfg.width = pixelSize.width
            cfg.height = pixelSize.height
        }
        cfg.showsCursor = false
        cfg.scalesToFit = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        return cfg
    }

    private func captureRawScreenshot(
        displayID: CGDirectDisplayID,
        backingScale: Double,
        targetWidth: Int,
        captureNativeResolution: Bool
    ) async throws -> CGImage {
        let (cached, fromCache) = try await resolveContentFilter(for: displayID)
        let cfg = makeScreenshotConfig(
            logicalWidth: cached.logicalWidth,
            logicalHeight: cached.logicalHeight,
            backingScale: backingScale,
            targetWidth: targetWidth,
            captureNativeResolution: captureNativeResolution
        )
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: cached.filter, configuration: cfg)
        } catch where fromCache {
            // Cached display filter became stale (e.g. display topology just changed): rebuild once and retry.
            contentFilterCache.invalidate()
            let (rebuilt, _) = try await resolveContentFilter(for: displayID)
            let retryCfg = makeScreenshotConfig(
                logicalWidth: rebuilt.logicalWidth,
                logicalHeight: rebuilt.logicalHeight,
                backingScale: backingScale,
                targetWidth: targetWidth,
                captureNativeResolution: captureNativeResolution
            )
            return try await SCScreenshotManager.captureImage(contentFilter: rebuilt.filter, configuration: retryCfg)
        }
    }

    public func captureHighDetailFrame() async throws -> CapturedFrame {
        try await captureFrame(fresh: true, maxWidth: Self.highDetailMaxWidth, mode: .highDetail)
    }

    /// Crops a `CapturedFrame` to a screen-coordinate ROI rectangle while preserving exact
    /// `DisplayGeometry` screen<->image coordinate mapping and frame context metadata
    /// (usable offline in tests as well as live captures).
    public static func cropFrame(
        _ frame: CapturedFrame,
        roiScreenRect: CGRect,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat = 0.78,
        encodeJPEG: Bool = true
    ) throws -> CapturedFrame {
        let bounds = frame.geometry.screenRect
        let clipped = roiScreenRect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 1.0, clipped.height >= 1.0 else {
            return try ensureJPEGIfNeeded(frame, encodeJPEG: encodeJPEG, jpegQuality: jpegQuality)
        }

        let rawW = max(1, frame.cgImage.width)
        let rawH = max(1, frame.cgImage.height)

        let rawMinX = Int(floor(((clipped.minX - bounds.minX) / max(1.0, bounds.width)) * Double(rawW)))
        let rawMinY = Int(floor(((clipped.minY - bounds.minY) / max(1.0, bounds.height)) * Double(rawH)))
        let rawMaxX = Int(ceil(((clipped.maxX - bounds.minX) / max(1.0, bounds.width)) * Double(rawW)))
        let rawMaxY = Int(ceil(((clipped.maxY - bounds.minY) / max(1.0, bounds.height)) * Double(rawH)))

        let pxX = max(0, min(rawW - 1, rawMinX))
        let pxY = max(0, min(rawH - 1, rawMinY))
        let pxW = max(1, min(rawW - pxX, rawMaxX - pxX))
        let pxH = max(1, min(rawH - pxY, rawMaxY - pxY))

        let pixelRect = CGRect(x: pxX, y: pxY, width: pxW, height: pxH)
        guard let cropped = frame.cgImage.cropping(to: pixelRect) else {
            return try ensureJPEGIfNeeded(frame, encodeJPEG: encodeJPEG, jpegQuality: jpegQuality)
        }

        // Compute the exact screen bounds corresponding to the integer-clamped pixel crop so
        // `toScreen` / `toImage` round-trips without subpixel drift.
        let actualOriginX = bounds.minX + (Double(pxX) / Double(rawW)) * bounds.width
        let actualOriginY = bounds.minY + (Double(pxY) / Double(rawH)) * bounds.height
        let actualScreenW = (Double(pxW) / Double(rawW)) * bounds.width
        let actualScreenH = (Double(pxH) / Double(rawH)) * bounds.height
        let actualBounds = CGRect(x: actualOriginX, y: actualOriginY, width: actualScreenW, height: actualScreenH)

        let croppedFrame = try ScreenCaptureManager.shared.buildCapturedFrame(
            rawImage: cropped,
            displayID: frame.geometry.displayID,
            bounds: actualBounds,
            backingScale: frame.geometry.backingScaleFactor,
            maxWidth: maxWidth ?? cropped.width,
            jpegQuality: jpegQuality,
            encodeJPEG: encodeJPEG,
            captureWindowContext: false
        )
        return croppedFrame.withContext(
            frameGeneration: frame.frameGeneration,
            activeWindowID: frame.activeWindowID,
            activeAppPID: frame.activeAppPID,
            windowFrame: frame.windowFrame
        )
    }

    private static func ensureJPEGIfNeeded(
        _ frame: CapturedFrame,
        encodeJPEG: Bool,
        jpegQuality: CGFloat
    ) throws -> CapturedFrame {
        guard encodeJPEG, frame.jpegData.isEmpty else { return frame }
        let encoded = try ScreenCaptureManager.shared.encodeJPEG(frame.cgImage, quality: jpegQuality)
        return CapturedFrame(
            cgImage: frame.cgImage,
            jpegData: encoded,
            geometry: frame.geometry,
            thumbnail: frame.thumbnail,
            capturedAt: frame.capturedAt,
            frameGeneration: frame.frameGeneration,
            activeWindowID: frame.activeWindowID,
            activeAppPID: frame.activeAppPID,
            windowFrame: frame.windowFrame,
            backdropCGImage: frame.backdropCGImage
        )
    }

    /// Computes mean absolute difference (0..255) between two 32x20 luma thumbnails.
    public static func thumbnailMAD(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 255.0 }
        var sum = 0
        for i in 0..<a.count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(a.count)
    }

    /// Samples a lightweight 32x20 luma thumbnail directly from the live persistent `SCStream`
    /// hot frame buffer without triggering JPEG encoding or a new screenshot capture.
    /// Returns `nil` when no recent stream frame (< 2s old) is available.
    public func latestStreamThumbnail() -> [UInt8]? {
        let (pb, ts) = lock.withLock { (latestPixelBuffer, latestTimestamp) }
        guard let pb, CFAbsoluteTimeGetCurrent() - ts < 2.0 else { return nil }
        guard let cg = makeCGImage(from: pb) else { return nil }
        return makeLumaThumbnail(cg, w: 32, h: 20)
    }

    // MARK: - Persistent SCStream

    private func ensureStream(for displayID: CGDirectDisplayID) async throws {
        let (hasStream, currentDisplay, excludedSelf) = lock.withLock {
            (stream != nil, streamDisplayID, streamExcludedSelf)
        }
        if Self.shouldReuseStream(
            hasStream: hasStream,
            streamDisplayID: currentDisplay,
            targetDisplayID: displayID,
            streamExcludedSelf: excludedSelf
        ) {
            return
        }

        let (resolved, _) = try await resolveContentFilter(for: displayID)
        let hasSelfExclusion = resolved.excludedSelf

        // If a stream is already running on this display without self-exclusion and our process is
        // still absent from SCShareableContent, avoid thrashing-recreating the same filter.
        if hasStream && currentDisplay == displayID && !excludedSelf && !hasSelfExclusion {
            return
        }

        stopStream()

        let cfg = SCStreamConfiguration()
        let backingScale = Self.backingScaleFactor(for: displayID)
        let pixelSize = Self.computeCapturePixelSize(
            logicalWidth: resolved.logicalWidth,
            logicalHeight: resolved.logicalHeight,
            backingScale: backingScale,
            targetMaxWidth: maxSendWidth
        )
        cfg.width = pixelSize.width
        cfg.height = pixelSize.height
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(Self.defaultStreamFrameRate))
        cfg.queueDepth = 2
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA

        let newStream = SCStream(filter: resolved.filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        try await newStream.startCapture()

        lock.withLock {
            self.stream = newStream
            self.streamDisplayID = displayID
            self.streamPixelWidth = pixelSize.width
            self.streamExcludedSelf = hasSelfExclusion
        }
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.withLock {
            latestPixelBuffer = pb
            latestTimestamp = CFAbsoluteTimeGetCurrent()
        }
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if self.stream === stream {
            self.stream = nil
            self.streamDisplayID = 0
            self.streamPixelWidth = 0
            self.streamExcludedSelf = false
        }
        lock.unlock()
    }

    // MARK: - Image processing

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    internal func buildCapturedFrame(
        rawImage: CGImage,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        backingScale: Double = 1.0,
        maxWidth: Int,
        jpegQuality: CGFloat? = nil,
        encodeJPEG: Bool = true,
        captureWindowContext: Bool = true
    ) throws -> CapturedFrame {
        let finalImg: CGImage
        if rawImage.width > maxWidth {
            let newH = max(1, Int(round(Double(rawImage.height) * Double(maxWidth) / Double(rawImage.width))))
            finalImg = resizeCGImage(rawImage, width: maxWidth, height: newH) ?? rawImage
        } else {
            finalImg = rawImage
        }

        let jpeg: Data = encodeJPEG
            ? try self.encodeJPEG(finalImg, quality: jpegQuality ?? self.jpegQuality)
            : Data()
        let thumb = makeLumaThumbnail(finalImg, w: 32, h: 20)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: bounds.origin.x,
            originY: bounds.origin.y,
            screenWidth: bounds.size.width,
            screenHeight: bounds.size.height,
            imageWidth: finalImg.width,
            imageHeight: finalImg.height,
            backingScaleFactor: backingScale
        )
        let winSnap = captureWindowContext ? ActionGate.captureActiveWindowSnapshot() : nil
        return CapturedFrame(
            cgImage: finalImg,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: thumb,
            capturedAt: CFAbsoluteTimeGetCurrent(),
            frameGeneration: captureWindowContext ? ActionGate.shared.currentGeneration : 0,
            activeWindowID: winSnap?.windowID,
            activeAppPID: winSnap?.pid,
            windowFrame: winSnap?.frame
        )
    }

    private func resizeCGImage(_ img: CGImage, width: Int, height: Int) -> CGImage? {
        guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }

    internal func encodeJPEG(_ img: CGImage, quality: CGFloat) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -2, userInfo: [NSLocalizedDescriptionKey: "JPEG encoder init failed"])
        }
        let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, img, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -3, userInfo: [NSLocalizedDescriptionKey: "JPEG finalize failed"])
        }
        return data as Data
    }

    private func makeLumaThumbnail(_ img: CGImage, w: Int, h: Int) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: w * h)
        guard let cs = CGColorSpace(name: CGColorSpace.linearGray) else { return bytes }
        bytes.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .low
                ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        return bytes
    }
}
