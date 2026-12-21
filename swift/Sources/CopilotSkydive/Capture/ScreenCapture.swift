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

    public var screenRect: CGRect {
        CGRect(x: originX, y: originY, width: screenWidth, height: screenHeight)
    }
}

public struct CapturedFrame: @unchecked Sendable {
    public let cgImage: CGImage
    public let jpegData: Data
    public let geometry: DisplayGeometry
    public let thumbnail: [UInt8]
    public let capturedAt: CFAbsoluteTime
}

/// High-performance native macOS screen capture powered by `ScreenCaptureKit`.
/// Maintains a low-FPS persistent `SCStream` hot-frame cache (excluding our own app windows)
/// for near-zero-latency captures, with instant `SCScreenshotManager` fallback.
public final class ScreenCaptureManager: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    public static let shared = ScreenCaptureManager()

    private let maxSendWidth: Int = 1280
    private let jpegQuality: CGFloat = 0.72
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let streamQueue = DispatchQueue(label: "com.copilot.skydive.sck", qos: .userInteractive)
    private let lock = NSLock()

    private var stream: SCStream?
    private var streamDisplayID: CGDirectDisplayID = 0
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestTimestamp: CFAbsoluteTime = 0
    private var latestGeometry: DisplayGeometry?

    private override init() {
        super.init()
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
        jpegQuality: CGFloat? = nil,
        roiScreenRect: CGRect? = nil
    ) async throws -> CapturedFrame {
        let (displayID, bounds) = activeDisplayBounds()
        let targetW = maxWidth ?? maxSendWidth
        let quality = jpegQuality ?? self.jpegQuality

        // Fast path: hot SCStream frame (< 0.45s old) when fresh is not explicitly forced,
        // no ROI crop is requested, and the cached stream has enough resolution for `targetW`.
        if !fresh && roiScreenRect == nil {
            _ = try? await ensureStream(for: displayID)
            lock.lock()
            let pb = latestPixelBuffer
            let ts = latestTimestamp
            let dispMatch = (streamDisplayID == displayID)
            lock.unlock()

            if dispMatch, let pb, (CFAbsoluteTimeGetCurrent() - ts) < 0.45 {
                let pbWidth = CVPixelBufferGetWidth(pb)
                if pbWidth >= min(targetW, Int(bounds.width)) {
                    if let rawCG = makeCGImage(from: pb) {
                        return try buildCapturedFrame(
                            rawImage: rawCG,
                            displayID: displayID,
                            bounds: bounds,
                            maxWidth: targetW,
                            jpegQuality: quality
                        )
                    }
                }
            }
        }

        // On-demand crisp capture via SCScreenshotManager (excludes our own process)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            throw NSError(domain: "CopilotSkydive.Capture", code: -1, userInfo: [
                NSLocalizedDescriptionKey: "未找到可截取的显示器"
            ])
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == myPID }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        if roiScreenRect != nil {
            // Capture native display resolution before cropping the ROI so text inside the crop stays razor-sharp.
            cfg.width = max(1, scDisplay.width)
            cfg.height = max(1, scDisplay.height)
        } else {
            let scale = Double(min(targetW, scDisplay.width)) / Double(max(1, scDisplay.width))
            cfg.width = max(1, Int(round(Double(scDisplay.width) * scale)))
            cfg.height = max(1, Int(round(Double(scDisplay.height) * scale)))
        }
        cfg.showsCursor = false
        cfg.scalesToFit = true
        cfg.pixelFormat = kCVPixelFormatType_32BGRA

        let cgImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        let fullFrame = try buildCapturedFrame(
            rawImage: cgImage,
            displayID: displayID,
            bounds: bounds,
            maxWidth: roiScreenRect != nil ? cgImage.width : targetW,
            jpegQuality: quality
        )
        if let roi = roiScreenRect {
            return try Self.cropFrame(fullFrame, roiScreenRect: roi, maxWidth: targetW, jpegQuality: quality)
        }
        return fullFrame
    }

    /// Crops a `CapturedFrame` to a screen-coordinate ROI rectangle while preserving exact
    /// `DisplayGeometry` screen<->image coordinate mapping (usable offline in tests as well as live captures).
    public static func cropFrame(
        _ frame: CapturedFrame,
        roiScreenRect: CGRect,
        maxWidth: Int? = nil,
        jpegQuality: CGFloat = 0.78
    ) throws -> CapturedFrame {
        let bounds = frame.geometry.screenRect
        let clipped = roiScreenRect.intersection(bounds)
        guard !clipped.isNull, clipped.width >= 1.0, clipped.height >= 1.0 else {
            return frame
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
            return frame
        }

        // Compute the exact screen bounds corresponding to the integer-clamped pixel crop so
        // `toScreen` / `toImage` round-trips without subpixel drift.
        let actualOriginX = bounds.minX + (Double(pxX) / Double(rawW)) * bounds.width
        let actualOriginY = bounds.minY + (Double(pxY) / Double(rawH)) * bounds.height
        let actualScreenW = (Double(pxW) / Double(rawW)) * bounds.width
        let actualScreenH = (Double(pxH) / Double(rawH)) * bounds.height
        let actualBounds = CGRect(x: actualOriginX, y: actualOriginY, width: actualScreenW, height: actualScreenH)

        return try ScreenCaptureManager.shared.buildCapturedFrame(
            rawImage: cropped,
            displayID: frame.geometry.displayID,
            bounds: actualBounds,
            maxWidth: maxWidth ?? cropped.width,
            jpegQuality: jpegQuality
        )
    }

    public func quickThumbnail() async -> [UInt8]? {
        guard let frame = try? await captureFrame(fresh: false, maxWidth: 640) else { return nil }
        return frame.thumbnail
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

    /// Wait briefly after a mutating action until the screen changes and settles (up to `timeoutMs`).
    public func waitSettled(beforeThumbnail: [UInt8]?, timeoutMs: Int = 900) async -> Bool {
        guard let before = beforeThumbnail else {
            try? await Task.sleep(nanoseconds: 180_000_000)
            return true
        }
        let deadline = CFAbsoluteTimeGetCurrent() + Double(timeoutMs) / 1000.0
        var changed = false
        var prev = before
        var stableTicks = 0

        while CFAbsoluteTimeGetCurrent() < deadline {
            try? await Task.sleep(nanoseconds: 90_000_000)
            guard let cur = await quickThumbnail() else { continue }
            if !changed {
                if Self.thumbnailMAD(before, cur) >= 1.6 {
                    changed = true
                    prev = cur
                    stableTicks = 0
                }
            } else {
                if Self.thumbnailMAD(prev, cur) < 0.8 {
                    stableTicks += 1
                    if stableTicks >= 2 { return true }
                } else {
                    stableTicks = 0
                }
                prev = cur
            }
        }
        return changed
    }

    // MARK: - Persistent SCStream

    private func ensureStream(for displayID: CGDirectDisplayID) async throws {
        lock.lock()
        let alreadyGood = (stream != nil && streamDisplayID == displayID)
        lock.unlock()
        if alreadyGood { return }

        stopStream()

        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) ?? content.displays.first else {
            return
        }
        let myPID = ProcessInfo.processInfo.processIdentifier
        let excludedApps = content.applications.filter { $0.processID == myPID }
        let filter = SCContentFilter(display: scDisplay, excludingApplications: excludedApps, exceptingWindows: [])

        let cfg = SCStreamConfiguration()
        let scale = Double(min(maxSendWidth, scDisplay.width)) / Double(max(1, scDisplay.width))
        cfg.width = max(1, Int(round(Double(scDisplay.width) * scale)))
        cfg.height = max(1, Int(round(Double(scDisplay.height) * scale)))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 6) // 6 fps hot ring — minimal CPU/GPU
        cfg.queueDepth = 2
        cfg.showsCursor = false
        cfg.pixelFormat = kCVPixelFormatType_32BGRA

        let newStream = SCStream(filter: filter, configuration: cfg, delegate: self)
        try newStream.addStreamOutput(self, type: .screen, sampleHandlerQueue: streamQueue)
        try await newStream.startCapture()

        lock.lock()
        self.stream = newStream
        self.streamDisplayID = displayID
        lock.unlock()
    }

    public func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let pb = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lock.lock()
        latestPixelBuffer = pb
        latestTimestamp = CFAbsoluteTimeGetCurrent()
        lock.unlock()
    }

    public func stream(_ stream: SCStream, didStopWithError error: Error) {
        lock.lock()
        if self.stream === stream {
            self.stream = nil
            self.streamDisplayID = 0
        }
        lock.unlock()
    }

    // MARK: - Image processing

    private func makeCGImage(from pixelBuffer: CVPixelBuffer) -> CGImage? {
        let ci = CIImage(cvPixelBuffer: pixelBuffer)
        return ciContext.createCGImage(ci, from: ci.extent)
    }

    private func buildCapturedFrame(
        rawImage: CGImage,
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        maxWidth: Int,
        jpegQuality: CGFloat? = nil
    ) throws -> CapturedFrame {
        let finalImg: CGImage
        if rawImage.width > maxWidth {
            let newH = max(1, Int(round(Double(rawImage.height) * Double(maxWidth) / Double(rawImage.width))))
            finalImg = resizeCGImage(rawImage, width: maxWidth, height: newH) ?? rawImage
        } else {
            finalImg = rawImage
        }

        let jpeg = try encodeJPEG(finalImg, quality: jpegQuality ?? self.jpegQuality)
        let thumb = makeLumaThumbnail(finalImg, w: 32, h: 20)
        let geo = DisplayGeometry(
            displayID: displayID,
            originX: bounds.origin.x,
            originY: bounds.origin.y,
            screenWidth: bounds.size.width,
            screenHeight: bounds.size.height,
            imageWidth: finalImg.width,
            imageHeight: finalImg.height
        )
        return CapturedFrame(
            cgImage: finalImg,
            jpegData: jpeg,
            geometry: geo,
            thumbnail: thumb,
            capturedAt: CFAbsoluteTimeGetCurrent()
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

    private func encodeJPEG(_ img: CGImage, quality: CGFloat) throws -> Data {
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
