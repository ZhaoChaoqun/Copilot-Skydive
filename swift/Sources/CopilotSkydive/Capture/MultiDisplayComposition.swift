import AppKit
@preconcurrency import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Immutable snapshot of an online macOS display's global CoreGraphics geometry and metadata.
public struct DisplayDescriptor: Equatable, Hashable, Sendable {
    public let displayID: CGDirectDisplayID
    /// Global CoreGraphics top-left-origin desktop bounds in points.
    public let bounds: CGRect
    public let backingScaleFactor: Double
    public let isMain: Bool
    public let name: String

    public init(
        displayID: CGDirectDisplayID,
        bounds: CGRect,
        backingScaleFactor: Double = 1.0,
        isMain: Bool = false,
        name: String = ""
    ) {
        self.displayID = displayID
        self.bounds = bounds
        self.backingScaleFactor = max(1.0, backingScaleFactor)
        self.isMain = isMain
        self.name = name
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(displayID)
        hasher.combine(bounds.origin.x)
        hasher.combine(bounds.origin.y)
        hasher.combine(bounds.size.width)
        hasher.combine(bounds.size.height)
        hasher.combine(backingScaleFactor)
        hasher.combine(isMain)
        hasher.combine(name)
    }

    /// Queries all currently online displays from CoreGraphics / AppKit, sorted deterministically
    /// for thumbnail strip presentation.
    public static func currentOnlineDisplays() -> [DisplayDescriptor] {
        var displayCount: UInt32 = 0
        var displayIDs: [CGDirectDisplayID] = []

        if CGGetOnlineDisplayList(0, nil, &displayCount) == .success, displayCount > 0 {
            var buffer = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
            var actualCount: UInt32 = 0
            if CGGetOnlineDisplayList(displayCount, &buffer, &actualCount) == .success, actualCount > 0 {
                displayIDs = Array(buffer.prefix(Int(actualCount)))
            }
        }

        let mainID = CGMainDisplayID()
        if displayIDs.isEmpty, mainID != kCGNullDirectDisplay {
            displayIDs = [mainID]
        }

        var localizedNamesByID: [CGDirectDisplayID: String] = [:]
        for screen in NSScreen.screens {
            if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                let id = CGDirectDisplayID(num.uint32Value)
                localizedNamesByID[id] = screen.localizedName
            }
        }

        let descriptors = displayIDs.map { id -> DisplayDescriptor in
            let isMain = (id == mainID)
            let bounds = CGDisplayBounds(id)
            let scale = ScreenCaptureManager.backingScaleFactor(for: id)
            let name = localizedNamesByID[id] ?? (isMain ? "Main Display" : "Display \(id)")
            return DisplayDescriptor(
                displayID: id,
                bounds: bounds,
                backingScaleFactor: scale,
                isMain: isMain,
                name: name
            )
        }

        return sortedForThumbnailStrip(descriptors)
    }

    /// Deterministic spatial ordering for the multi-display thumbnail strip:
    /// `bounds.minX` ascending, then `bounds.minY` ascending, then `displayID` ascending.
    public static func sortedForThumbnailStrip(_ displays: [DisplayDescriptor]) -> [DisplayDescriptor] {
        displays.sorted { lhs, rhs in
            if lhs.bounds.minX != rhs.bounds.minX {
                return lhs.bounds.minX < rhs.bounds.minX
            }
            if lhs.bounds.minY != rhs.bounds.minY {
                return lhs.bounds.minY < rhs.bounds.minY
            }
            return lhs.displayID < rhs.displayID
        }
    }
}

/// Pure, deterministic layout describing how a focused display's main view and optional bottom
/// multi-display thumbnail strip are arranged in composite picture-pixel coordinates (top-left origin).
public struct MultiDisplayLayout: Equatable, Sendable {
    public struct ThumbnailSlot: Equatable, Sendable {
        public let index: Int
        public let displayID: CGDirectDisplayID
        public let desktopBounds: CGRect
        /// Slot rectangle in composite picture pixels with a top-left origin.
        public let slotRect: CGRect
        public let isFocusedDisplay: Bool
        public let isCursorDisplay: Bool

        public init(
            index: Int,
            displayID: CGDirectDisplayID,
            desktopBounds: CGRect,
            slotRect: CGRect,
            isFocusedDisplay: Bool,
            isCursorDisplay: Bool
        ) {
            self.index = index
            self.displayID = displayID
            self.desktopBounds = desktopBounds
            self.slotRect = slotRect
            self.isFocusedDisplay = isFocusedDisplay
            self.isCursorDisplay = isCursorDisplay
        }
    }

    public enum HitRegion: Equatable, Sendable {
        case mainView(displayID: CGDirectDisplayID, localPicturePoint: CGPoint)
        case thumbnail(slot: ThumbnailSlot)
        case gap
    }

    public let isMultiDisplay: Bool
    public let focusedDisplayID: CGDirectDisplayID
    public let cursorDisplayID: CGDirectDisplayID
    public let compositeWidth: Int
    public let compositeHeight: Int
    /// Main view rectangle in composite picture pixels (top-left origin `(0, 0, mainW, mainH)`).
    public let mainViewRect: CGRect
    /// Bottom thumbnail strip rectangle in composite picture pixels (`.zero` when single-display).
    public let thumbnailStripRect: CGRect
    /// Ordered thumbnail slots (`[]` when single-display).
    public let thumbnails: [ThumbnailSlot]
    public let mainDisplayGeometry: DisplayGeometry

    public init(
        isMultiDisplay: Bool,
        focusedDisplayID: CGDirectDisplayID,
        cursorDisplayID: CGDirectDisplayID,
        compositeWidth: Int,
        compositeHeight: Int,
        mainViewRect: CGRect,
        thumbnailStripRect: CGRect,
        thumbnails: [ThumbnailSlot],
        mainDisplayGeometry: DisplayGeometry
    ) {
        self.isMultiDisplay = isMultiDisplay
        self.focusedDisplayID = focusedDisplayID
        self.cursorDisplayID = cursorDisplayID
        self.compositeWidth = compositeWidth
        self.compositeHeight = compositeHeight
        self.mainViewRect = mainViewRect
        self.thumbnailStripRect = thumbnailStripRect
        self.thumbnails = thumbnails
        self.mainDisplayGeometry = mainDisplayGeometry
    }

    public static func == (lhs: MultiDisplayLayout, rhs: MultiDisplayLayout) -> Bool {
        lhs.isMultiDisplay == rhs.isMultiDisplay
            && lhs.focusedDisplayID == rhs.focusedDisplayID
            && lhs.cursorDisplayID == rhs.cursorDisplayID
            && lhs.compositeWidth == rhs.compositeWidth
            && lhs.compositeHeight == rhs.compositeHeight
            && lhs.mainViewRect == rhs.mainViewRect
            && lhs.thumbnailStripRect == rhs.thumbnailStripRect
            && lhs.thumbnails == rhs.thumbnails
            && lhs.mainDisplayGeometry.displayID == rhs.mainDisplayGeometry.displayID
            && lhs.mainDisplayGeometry.originX == rhs.mainDisplayGeometry.originX
            && lhs.mainDisplayGeometry.originY == rhs.mainDisplayGeometry.originY
            && lhs.mainDisplayGeometry.screenWidth == rhs.mainDisplayGeometry.screenWidth
            && lhs.mainDisplayGeometry.screenHeight == rhs.mainDisplayGeometry.screenHeight
            && lhs.mainDisplayGeometry.imageWidth == rhs.mainDisplayGeometry.imageWidth
            && lhs.mainDisplayGeometry.imageHeight == rhs.mainDisplayGeometry.imageHeight
            && lhs.mainDisplayGeometry.backingScaleFactor == rhs.mainDisplayGeometry.backingScaleFactor
    }

    /// Computes a composite layout for the current display topology.
    /// When only one display is online or `singleDisplayLocked` is true, returns the zero-overhead
    /// single-display fast path with no thumbnail strip.
    public static func compute(
        displays: [DisplayDescriptor],
        focusedDisplayID: CGDirectDisplayID,
        cursorDisplayID: CGDirectDisplayID,
        mainImageWidth: Int,
        mainImageHeight: Int,
        singleDisplayLocked: Bool = false,
        stripHeight: Int = 112,
        gap: Int = 8
    ) -> MultiDisplayLayout {
        let mainW = max(1, mainImageWidth)
        let mainH = max(1, mainImageHeight)
        let sorted = DisplayDescriptor.sortedForThumbnailStrip(displays)

        let focusedDescriptor = sorted.first(where: { $0.displayID == focusedDisplayID })
            ?? sorted.first(where: { $0.isMain })
            ?? sorted.first
        let effectiveFocusedID = focusedDescriptor?.displayID ?? focusedDisplayID
        let focusedBounds = focusedDescriptor?.bounds ?? CGRect(x: 0, y: 0, width: mainW, height: mainH)
        let focusedScale = focusedDescriptor?.backingScaleFactor ?? 1.0

        let mainGeometry = DisplayGeometry(
            displayID: effectiveFocusedID,
            originX: Double(focusedBounds.origin.x),
            originY: Double(focusedBounds.origin.y),
            screenWidth: max(1.0, Double(focusedBounds.width)),
            screenHeight: max(1.0, Double(focusedBounds.height)),
            imageWidth: mainW,
            imageHeight: mainH,
            backingScaleFactor: focusedScale
        )

        let mainRect = CGRect(x: 0, y: 0, width: mainW, height: mainH)

        // Single-display fast path: zero strip overhead.
        if sorted.count <= 1 || singleDisplayLocked {
            return MultiDisplayLayout(
                isMultiDisplay: false,
                focusedDisplayID: effectiveFocusedID,
                cursorDisplayID: cursorDisplayID,
                compositeWidth: mainW,
                compositeHeight: mainH,
                mainViewRect: mainRect,
                thumbnailStripRect: .zero,
                thumbnails: [],
                mainDisplayGeometry: mainGeometry
            )
        }

        let effectiveGap = max(0, gap)
        let effectiveStripHeight = max(16, stripHeight)
        let stripY = mainH + effectiveGap
        let stripRect = CGRect(x: 0, y: stripY, width: mainW, height: effectiveStripHeight)
        let compositeH = mainH + effectiveGap + effectiveStripHeight

        let count = sorted.count
        let desiredPad: CGFloat = 8.0
        let hPad: CGFloat = CGFloat(mainW) > CGFloat(count + 1) * (desiredPad + 2.0)
            ? desiredPad
            : max(1.0, floor(CGFloat(mainW) / CGFloat((count + 1) * 4)))
        let vPad: CGFloat = min(8.0, floor(CGFloat(effectiveStripHeight) * 0.12))
        let maxThumbH = max(1.0, CGFloat(effectiveStripHeight) - 2.0 * vPad)
        let availableTotalW = max(CGFloat(count), CGFloat(mainW) - hPad * CGFloat(count + 1))

        let naturalSizes: [(w: CGFloat, h: CGFloat)] = sorted.map { display in
            let bw = max(1.0, display.bounds.width)
            let bh = max(1.0, display.bounds.height)
            let aspect = max(0.2, bw / bh)
            return (w: maxThumbH * aspect, h: maxThumbH)
        }

        let sumNaturalW = naturalSizes.reduce(CGFloat(0)) { $0 + $1.w }
        let fitScale = min(1.0, availableTotalW / max(1.0, sumNaturalW))

        let fittedSizes: [(w: CGFloat, h: CGFloat)] = naturalSizes.map { size in
            (
                w: max(1.0, floor(size.w * fitScale)),
                h: max(1.0, floor(size.h * fitScale))
            )
        }

        let totalRowW = fittedSizes.reduce(CGFloat(0)) { $0 + $1.w } + hPad * CGFloat(max(0, count - 1))
        var cursorX = max(hPad, floor((CGFloat(mainW) - totalRowW) / 2.0))

        var slots: [ThumbnailSlot] = []
        slots.reserveCapacity(count)
        for (idx, display) in sorted.enumerated() {
            let size = fittedSizes[idx]
            let slotY = CGFloat(stripY) + floor((CGFloat(effectiveStripHeight) - size.h) / 2.0)
            let slotRect = CGRect(x: cursorX, y: slotY, width: size.w, height: size.h)
            slots.append(
                ThumbnailSlot(
                    index: idx,
                    displayID: display.displayID,
                    desktopBounds: display.bounds,
                    slotRect: slotRect,
                    isFocusedDisplay: display.displayID == effectiveFocusedID,
                    isCursorDisplay: display.displayID == cursorDisplayID
                )
            )
            cursorX += size.w + hPad
        }

        return MultiDisplayLayout(
            isMultiDisplay: true,
            focusedDisplayID: effectiveFocusedID,
            cursorDisplayID: cursorDisplayID,
            compositeWidth: mainW,
            compositeHeight: compositeH,
            mainViewRect: mainRect,
            thumbnailStripRect: stripRect,
            thumbnails: slots,
            mainDisplayGeometry: mainGeometry
        )
    }

    /// Classifies a top-left-origin point in composite picture pixels into the main view,
    /// a display thumbnail slot, or non-interactive gap/padding.
    public func hitTest(compositePoint: CGPoint) -> HitRegion {
        guard compositePoint.x.isFinite, compositePoint.y.isFinite else {
            return .gap
        }
        if mainViewRect.contains(compositePoint) {
            return .mainView(
                displayID: focusedDisplayID,
                localPicturePoint: CGPoint(
                    x: compositePoint.x - mainViewRect.minX,
                    y: compositePoint.y - mainViewRect.minY
                )
            )
        }
        for slot in thumbnails where slot.slotRect.contains(compositePoint) {
            return .thumbnail(slot: slot)
        }
        return .gap
    }

    /// Formats the thumbnail display desktop bounds in thumbnail strip order for prompt context.
    /// Example: `"Display IDs in thumbnail order (left,top,right,bottom in desktop points): 1(0,0,1512,982), 2(1512,0,3432,1080)"`
    public func thumbnailBoundsSummaryLine() -> String {
        guard !thumbnails.isEmpty else { return "" }
        let entries = thumbnails.map { slot -> String in
            let b = slot.desktopBounds
            let left = Int(round(b.minX))
            let top = Int(round(b.minY))
            let right = Int(round(b.maxX))
            let bottom = Int(round(b.maxY))
            return "\(slot.displayID)(\(left),\(top),\(right),\(bottom))"
        }
        return "Display IDs in thumbnail order (left,top,right,bottom in desktop points): " + entries.joined(separator: ", ")
    }
}

/// CoreGraphics compositor for rendering the focused display's main view above a bottom
/// multi-display thumbnail strip and encoding the result as JPEG.
public enum MultiDisplayComposition {
    /// Renders `mainImage` and per-display `thumbnails` according to `layout`, returning the
    /// composite `CGImage` and its encoded JPEG bytes.
    public static func compose(
        mainImage: CGImage,
        layout: MultiDisplayLayout,
        thumbnails: [CGDirectDisplayID: CGImage],
        jpegQuality: CGFloat = 0.65
    ) -> (cgImage: CGImage, jpegData: Data)? {
        if !layout.isMultiDisplay {
            guard let jpeg = encodeJPEG(mainImage, quality: jpegQuality) else {
                return nil
            }
            return (mainImage, jpeg)
        }

        let width = layout.compositeWidth
        let height = layout.compositeHeight
        guard width > 0, height > 0 else { return nil }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        let totalH = CGFloat(height)

        // Converts a top-left-origin CGRect to CoreGraphics' bottom-left-origin coordinate space.
        func cgRect(for topLeftRect: CGRect) -> CGRect {
            CGRect(
                x: topLeftRect.minX,
                y: totalH - topLeftRect.maxY,
                width: topLeftRect.width,
                height: topLeftRect.height
            )
        }

        // Fill dark neutral background across the entire canvas (gap + thumbnail strip).
        ctx.setFillColor(red: 24.0 / 255.0, green: 26.0 / 255.0, blue: 30.0 / 255.0, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        // Draw focused main view at the top of the composite image.
        ctx.draw(mainImage, in: cgRect(for: layout.mainViewRect))

        // Explicitly fill the bottom thumbnail strip area with dark neutral background.
        if !layout.thumbnailStripRect.isEmpty {
            ctx.setFillColor(red: 24.0 / 255.0, green: 26.0 / 255.0, blue: 30.0 / 255.0, alpha: 1.0)
            ctx.fill(cgRect(for: layout.thumbnailStripRect))
        }

        // Render each display thumbnail and its status border.
        for slot in layout.thumbnails {
            let drawRect = cgRect(for: slot.slotRect)
            if let thumbImage = thumbnails[slot.displayID] {
                ctx.draw(thumbImage, in: drawRect)
            } else {
                // Clean neutral gray placeholder for unavailable/stale thumbnail.
                ctx.setFillColor(red: 68.0 / 255.0, green: 72.0 / 255.0, blue: 78.0 / 255.0, alpha: 1.0)
                ctx.fill(drawRect)
            }

            if slot.isCursorDisplay {
                // Crisp 3px red outline marks the mouse's display.
                ctx.setStrokeColor(red: 239.0 / 255.0, green: 68.0 / 255.0, blue: 68.0 / 255.0, alpha: 1.0)
                ctx.setLineWidth(3.0)
                ctx.stroke(drawRect.insetBy(dx: 0.5, dy: 0.5))
            } else if slot.isFocusedDisplay {
                // Subtle white highlight outline for focused display when cursor is elsewhere.
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.85)
                ctx.setLineWidth(2.0)
                ctx.stroke(drawRect)
            } else {
                // Dim border for non-focused, non-cursor displays.
                ctx.setStrokeColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22)
                ctx.setLineWidth(1.0)
                ctx.stroke(drawRect.insetBy(dx: 0.5, dy: 0.5))
            }
        }

        guard let compositeImage = ctx.makeImage(),
              let jpegData = encodeJPEG(compositeImage, quality: jpegQuality) else {
            return nil
        }
        return (compositeImage, jpegData)
    }

    private static func encodeJPEG(_ image: CGImage, quality: CGFloat) -> Data? {
        let clampedQuality = min(max(quality, 0.1), 1.0)
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: clampedQuality
        ]
        CGImageDestinationAddImage(dest, image, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            return nil
        }
        return data as Data
    }
}

/// Thread-safe, throttled per-display thumbnail cache with epoch invalidation and in-flight
/// deduplication so secondary displays never block main-view capture.
public final class DisplayThumbnailSource: @unchecked Sendable {
    public typealias CaptureProvider = @Sendable (CGDirectDisplayID, Int) async -> CGImage?
    public typealias NowProvider = @Sendable () -> TimeInterval

    public let minRefreshInterval: TimeInterval

    private let lock = NSLock()
    private let captureProvider: CaptureProvider
    private let nowProvider: NowProvider

    private var cachedImages: [CGDirectDisplayID: CGImage] = [:]
    private var thumbnailCaptureEpoch: UInt64 = 0
    private var thumbnailCaptureInFlight: Set<CGDirectDisplayID> = []
    private var lastCaptureTime: [CGDirectDisplayID: TimeInterval] = [:]

    public init(
        minRefreshInterval: TimeInterval = 2.0,
        captureProvider: CaptureProvider? = nil,
        nowProvider: NowProvider? = nil
    ) {
        self.minRefreshInterval = max(0.0, minRefreshInterval)
        self.captureProvider = captureProvider ?? Self.defaultLiveCaptureProvider
        self.nowProvider = nowProvider ?? { CFAbsoluteTimeGetCurrent() }
    }

    /// Current invalidation epoch (monotonically incremented by `invalidateAll()`).
    public var currentEpoch: UInt64 {
        lock.withLock { thumbnailCaptureEpoch }
    }

    /// Non-blocking instant lookup of currently cached thumbnail images for the requested displays.
    public func cachedThumbnails(for displayIDs: [CGDirectDisplayID]) -> [CGDirectDisplayID: CGImage] {
        lock.withLock {
            var result: [CGDirectDisplayID: CGImage] = [:]
            result.reserveCapacity(displayIDs.count)
            for id in displayIDs {
                if let img = cachedImages[id] {
                    result[id] = img
                }
            }
            return result
        }
    }

    /// Refreshes stale thumbnails for `displays` (skipping `focusedDisplayID`, displays already
    /// in flight, and displays refreshed within `minRefreshInterval`). Any result whose capture
    /// began before an `invalidateAll()` call is discarded.
    public func refreshIfNeeded(
        displays: [DisplayDescriptor],
        excluding focusedDisplayID: CGDirectDisplayID? = nil,
        maxThumbWidth: Int = 280
    ) async {
        let clampedWidth = max(32, maxThumbWidth)
        let now = nowProvider()

        let (targets, startEpoch): ([CGDirectDisplayID], UInt64) = lock.withLock {
            let epoch = thumbnailCaptureEpoch
            var selected: [CGDirectDisplayID] = []
            for display in displays {
                let id = display.displayID
                if let focusedDisplayID, id == focusedDisplayID {
                    continue
                }
                if thumbnailCaptureInFlight.contains(id) {
                    continue
                }
                if let last = lastCaptureTime[id], (now - last) < minRefreshInterval {
                    continue
                }
                thumbnailCaptureInFlight.insert(id)
                selected.append(id)
            }
            return (selected, epoch)
        }

        guard !targets.isEmpty else { return }

        let provider = captureProvider
        let clock = nowProvider

        await withTaskGroup(of: Void.self) { group in
            for displayID in targets {
                group.addTask { [weak self] in
                    let image = await provider(displayID, clampedWidth)
                    let finishedAt = clock()
                    guard let self else { return }
                    self.lock.withLock {
                        guard self.thumbnailCaptureEpoch == startEpoch else {
                            // Topology changed mid-capture: drop stale result and leave newer epoch untouched.
                            return
                        }
                        self.thumbnailCaptureInFlight.remove(displayID)
                        self.lastCaptureTime[displayID] = finishedAt
                        if let image {
                            self.cachedImages[displayID] = image
                        }
                    }
                }
            }
        }
    }

    /// Bumps the capture epoch and clears all cached thumbnails and timestamps (e.g., on display topology change).
    public func invalidateAll() {
        lock.withLock {
            thumbnailCaptureEpoch &+= 1
            cachedImages.removeAll()
            lastCaptureTime.removeAll()
            thumbnailCaptureInFlight.removeAll()
        }
    }

    /// Directly inserts a thumbnail into the cache (useful for reusing the focused main frame and in tests).
    public func storeThumbnail(_ image: CGImage, for displayID: CGDirectDisplayID) {
        let now = nowProvider()
        lock.withLock {
            cachedImages[displayID] = image
            lastCaptureTime[displayID] = now
        }
    }

    // MARK: - Default ScreenCaptureKit thumbnail capture

    private static let defaultLiveCaptureProvider: CaptureProvider = { displayID, maxWidth in
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayID }) else {
                return nil
            }
            let myPID = ProcessInfo.processInfo.processIdentifier
            let excludedApps = content.applications.filter { $0.processID == myPID }
            let filter = SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: []
            )
            let cfg = SCStreamConfiguration()
            let logicalW = max(1, scDisplay.width)
            let logicalH = max(1, scDisplay.height)
            let outW = min(max(32, maxWidth), logicalW)
            let outH = max(1, Int(round(Double(logicalH) * Double(outW) / Double(logicalW))))
            cfg.width = outW
            cfg.height = outH
            cfg.showsCursor = false
            cfg.scalesToFit = true
            cfg.pixelFormat = kCVPixelFormatType_32BGRA
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
        } catch {
            return nil
        }
    }
}
