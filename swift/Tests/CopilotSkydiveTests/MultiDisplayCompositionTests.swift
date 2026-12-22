@preconcurrency import CoreGraphics
import Foundation
import ImageIO
import XCTest
@testable import CopilotSkydive

final class MultiDisplayCompositionTests: XCTestCase {

    // MARK: - Helpers

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ initialValue: Value) {
            self.storage = initialValue
        }

        func get() -> Value {
            lock.withLock { storage }
        }

        func set(_ newValue: Value) {
            lock.withLock { storage = newValue }
        }

        @discardableResult
        func mutate<T>(_ body: (inout Value) -> T) -> T {
            lock.withLock { body(&storage) }
        }
    }

    private final class AsyncGate: @unchecked Sendable {
        private let lock = NSLock()
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { cont in
                let resumeNow: Bool = lock.withLock {
                    if isOpen { return true }
                    waiters.append(cont)
                    return false
                }
                if resumeNow {
                    cont.resume()
                }
            }
        }

        func open() {
            let pending: [CheckedContinuation<Void, Never>] = lock.withLock {
                isOpen = true
                let list = waiters
                waiters.removeAll()
                return list
            }
            for cont in pending {
                cont.resume()
            }
        }
    }

    private func makeSolidImage(
        width: Int,
        height: Int,
        r: UInt8,
        g: UInt8,
        b: UInt8,
        a: UInt8 = 255
    ) -> CGImage {
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(
            red: CGFloat(r) / 255.0,
            green: CGFloat(g) / 255.0,
            blue: CGFloat(b) / 255.0,
            alpha: CGFloat(a) / 255.0
        )
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    /// Reads an RGBA pixel from `image` using top-left-origin pixel coordinates `(x, y)`.
    private func readRGBA(from image: CGImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
        let w = image.width
        let h = image.height
        XCTAssertTrue(x >= 0 && x < w && y >= 0 && y < h, "Pixel (\(x), \(y)) out of bounds \(w)x\(h)")
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        bytes.withUnsafeMutableBytes { ptr in
            if let ctx = CGContext(
                data: ptr.baseAddress,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: w * 4,
                space: cs,
                bitmapInfo: bitmapInfo
            ) {
                ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
        }
        let offset = (y * w + x) * 4
        return (bytes[offset], bytes[offset + 1], bytes[offset + 2], bytes[offset + 3])
    }

    // MARK: - Single-Display Fast Path

    func testSingleDisplayFastPathHasZeroStripOverhead() {
        let main = DisplayDescriptor(
            displayID: 1,
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            backingScaleFactor: 2.0,
            isMain: true,
            name: "Built-in Retina Display"
        )

        let layout = MultiDisplayLayout.compute(
            displays: [main],
            focusedDisplayID: 1,
            cursorDisplayID: 1,
            mainImageWidth: 1280,
            mainImageHeight: 831
        )

        XCTAssertFalse(layout.isMultiDisplay)
        XCTAssertEqual(layout.focusedDisplayID, 1)
        XCTAssertEqual(layout.cursorDisplayID, 1)
        XCTAssertEqual(layout.compositeWidth, 1280)
        XCTAssertEqual(layout.compositeHeight, 831)
        XCTAssertEqual(layout.mainViewRect, CGRect(x: 0, y: 0, width: 1280, height: 831))
        XCTAssertEqual(layout.thumbnailStripRect, .zero)
        XCTAssertTrue(layout.thumbnails.isEmpty)
        XCTAssertEqual(layout.mainDisplayGeometry.displayID, 1)
        XCTAssertEqual(layout.mainDisplayGeometry.screenWidth, 1512, accuracy: 1e-6)
        XCTAssertEqual(layout.mainDisplayGeometry.screenHeight, 982, accuracy: 1e-6)
        XCTAssertEqual(layout.mainDisplayGeometry.backingScaleFactor, 2.0, accuracy: 1e-6)
        XCTAssertEqual(layout.thumbnailBoundsSummaryLine(), "")

        // Compose fast path returns exact mainImage dimensions and valid JPEG.
        let mainImg = makeSolidImage(width: 1280, height: 831, r: 40, g: 100, b: 200)
        let composed = MultiDisplayComposition.compose(
            mainImage: mainImg,
            layout: layout,
            thumbnails: [:]
        )
        XCTAssertNotNil(composed)
        XCTAssertEqual(composed?.cgImage.width, 1280)
        XCTAssertEqual(composed?.cgImage.height, 831)
        XCTAssertFalse(composed?.jpegData.isEmpty ?? true)
    }

    func testSingleDisplayLockedForcesSingleDisplayEvenWithMultipleDisplays() {
        let d1 = DisplayDescriptor(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true)
        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080), isMain: false)

        let layout = MultiDisplayLayout.compute(
            displays: [d1, d2],
            focusedDisplayID: 2,
            cursorDisplayID: 1,
            mainImageWidth: 1280,
            mainImageHeight: 720,
            singleDisplayLocked: true
        )

        XCTAssertFalse(layout.isMultiDisplay)
        XCTAssertEqual(layout.focusedDisplayID, 2)
        XCTAssertEqual(layout.cursorDisplayID, 1)
        XCTAssertEqual(layout.compositeWidth, 1280)
        XCTAssertEqual(layout.compositeHeight, 720)
        XCTAssertEqual(layout.thumbnailStripRect, .zero)
        XCTAssertTrue(layout.thumbnails.isEmpty)
        XCTAssertEqual(layout.mainDisplayGeometry.displayID, 2)
        XCTAssertEqual(layout.mainDisplayGeometry.originX, 1512, accuracy: 1e-6)
    }

    // MARK: - Spatial Sorting

    func testSpatialSortingThreeDisplaysLeftToRightTopToBottom() {
        // Intentionally shuffled order:
        // - ID 30: center-bottom (x: 0, y: 0)
        // - ID 10: far-right     (x: 1920, y: -200)
        // - ID 20: center-top    (x: 0, y: -1080)
        // - ID 40: far-left      (x: -1440, y: 100)
        let centerBottom = DisplayDescriptor(displayID: 30, bounds: CGRect(x: 0, y: 0, width: 1920, height: 1080), isMain: true)
        let farRight = DisplayDescriptor(displayID: 10, bounds: CGRect(x: 1920, y: -200, width: 2560, height: 1440))
        let centerTop = DisplayDescriptor(displayID: 20, bounds: CGRect(x: 0, y: -1080, width: 1920, height: 1080))

        let sorted3 = DisplayDescriptor.sortedForThumbnailStrip([farRight, centerBottom, centerTop])
        XCTAssertEqual(sorted3.map(\.displayID), [20, 30, 10])

        let farLeft = DisplayDescriptor(displayID: 40, bounds: CGRect(x: -1440, y: 100, width: 1440, height: 900))
        let sorted4 = DisplayDescriptor.sortedForThumbnailStrip([farRight, centerBottom, farLeft, centerTop])
        XCTAssertEqual(sorted4.map(\.displayID), [40, 20, 30, 10])

        // Tie-breaker by displayID ascending when origin matches.
        let tieHigh = DisplayDescriptor(displayID: 99, bounds: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let tieLow = DisplayDescriptor(displayID: 5, bounds: CGRect(x: 0, y: 0, width: 1280, height: 720))
        let sortedTie = DisplayDescriptor.sortedForThumbnailStrip([tieHigh, tieLow])
        XCTAssertEqual(sortedTie.map(\.displayID), [5, 99])

        // DisplayDescriptor conforms to Hashable & Equatable.
        let set: Set<DisplayDescriptor> = [centerBottom, centerTop, centerBottom]
        XCTAssertEqual(set.count, 2)
    }

    // MARK: - Layout & Hit Testing

    func testMultiDisplayLayoutHitTestingAndCoordinateMapping() {
        let d1 = DisplayDescriptor(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), backingScaleFactor: 2.0, isMain: true)
        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080), backingScaleFactor: 1.0, isMain: false)
        let d3 = DisplayDescriptor(displayID: 3, bounds: CGRect(x: 3432, y: 0, width: 1080, height: 1920), backingScaleFactor: 1.0, isMain: false)

        let layout = MultiDisplayLayout.compute(
            displays: [d3, d1, d2], // intentionally unsorted
            focusedDisplayID: 1,
            cursorDisplayID: 2,
            mainImageWidth: 1280,
            mainImageHeight: 831,
            stripHeight: 112,
            gap: 8
        )

        XCTAssertTrue(layout.isMultiDisplay)
        XCTAssertEqual(layout.compositeWidth, 1280)
        XCTAssertEqual(layout.compositeHeight, 831 + 8 + 112)
        XCTAssertEqual(layout.mainViewRect, CGRect(x: 0, y: 0, width: 1280, height: 831))
        XCTAssertEqual(layout.thumbnailStripRect, CGRect(x: 0, y: 839, width: 1280, height: 112))
        XCTAssertEqual(layout.thumbnails.count, 3)
        XCTAssertEqual(layout.thumbnails.map(\.displayID), [1, 2, 3])
        XCTAssertEqual(layout.thumbnails.map(\.index), [0, 1, 2])
        XCTAssertTrue(layout.thumbnails[0].isFocusedDisplay)
        XCTAssertFalse(layout.thumbnails[0].isCursorDisplay)
        XCTAssertFalse(layout.thumbnails[1].isFocusedDisplay)
        XCTAssertTrue(layout.thumbnails[1].isCursorDisplay)

        // Verify left-to-right spacing (8px gap), containment, vertical centering, and aspect ratio.
        for i in 0..<layout.thumbnails.count {
            let slot = layout.thumbnails[i]
            XCTAssertTrue(layout.thumbnailStripRect.contains(slot.slotRect))
            XCTAssertEqual(slot.slotRect.midY, layout.thumbnailStripRect.midY, accuracy: 1.0)
            let expectedAspect = slot.desktopBounds.width / slot.desktopBounds.height
            let actualAspect = slot.slotRect.width / slot.slotRect.height
            XCTAssertEqual(actualAspect, expectedAspect, accuracy: 0.05)
            if i + 1 < layout.thumbnails.count {
                let nextSlot = layout.thumbnails[i + 1]
                XCTAssertEqual(nextSlot.slotRect.minX - slot.slotRect.maxX, 8.0, accuracy: 0.5)
            }
        }

        // Hit-test main view top-left origin & interior point.
        XCTAssertEqual(
            layout.hitTest(compositePoint: CGPoint(x: 0, y: 0)),
            .mainView(displayID: 1, localPicturePoint: CGPoint(x: 0, y: 0))
        )
        XCTAssertEqual(
            layout.hitTest(compositePoint: CGPoint(x: 412.5, y: 205.25)),
            .mainView(displayID: 1, localPicturePoint: CGPoint(x: 412.5, y: 205.25))
        )

        // Hit-test vertical gap between main view and thumbnail strip.
        XCTAssertEqual(layout.hitTest(compositePoint: CGPoint(x: 640, y: 834)), .gap)

        // Hit-test each thumbnail slot center.
        for slot in layout.thumbnails {
            let center = CGPoint(x: slot.slotRect.midX, y: slot.slotRect.midY)
            XCTAssertEqual(layout.hitTest(compositePoint: center), .thumbnail(slot: slot))
        }

        // Hit-test horizontal gap between slot 0 and slot 1.
        let between01 = CGPoint(
            x: (layout.thumbnails[0].slotRect.maxX + layout.thumbnails[1].slotRect.minX) / 2.0,
            y: layout.thumbnailStripRect.midY
        )
        XCTAssertEqual(layout.hitTest(compositePoint: between01), .gap)

        // Hit-test out-of-bounds and non-finite points.
        XCTAssertEqual(layout.hitTest(compositePoint: CGPoint(x: -5, y: 10)), .gap)
        XCTAssertEqual(layout.hitTest(compositePoint: CGPoint(x: 1280, y: 10)), .gap)
        XCTAssertEqual(layout.hitTest(compositePoint: CGPoint(x: CGFloat.nan, y: 10)), .gap)
    }

    // MARK: - Thumbnail Bounds Summary Line

    func testThumbnailBoundsSummaryLineExactFormatting() {
        let d1 = DisplayDescriptor(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true)
        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080), isMain: false)

        let layout = MultiDisplayLayout.compute(
            displays: [d2, d1],
            focusedDisplayID: 1,
            cursorDisplayID: 1,
            mainImageWidth: 1280,
            mainImageHeight: 831
        )

        XCTAssertEqual(
            layout.thumbnailBoundsSummaryLine(),
            "Display IDs in thumbnail order (left,top,right,bottom in desktop points): 1(0,0,1512,982), 2(1512,0,3432,1080)"
        )

        // Negative origin display to the left of main.
        let left = DisplayDescriptor(displayID: 7, bounds: CGRect(x: -1920, y: -120, width: 1920, height: 1080))
        let layoutWithNegative = MultiDisplayLayout.compute(
            displays: [d1, left],
            focusedDisplayID: 1,
            cursorDisplayID: 7,
            mainImageWidth: 1280,
            mainImageHeight: 831
        )
        XCTAssertEqual(
            layoutWithNegative.thumbnailBoundsSummaryLine(),
            "Display IDs in thumbnail order (left,top,right,bottom in desktop points): 7(-1920,-120,0,960), 1(0,0,1512,982)"
        )
    }

    // MARK: - Compositor Rendering & JPEG Encoding

    func testComposeRendersMainViewThumbnailsRedCursorBorderAndGrayPlaceholder() throws {
        let d1 = DisplayDescriptor(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1600, height: 1000), isMain: true)
        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1600, y: 0, width: 1920, height: 1080), isMain: false)

        let layout = MultiDisplayLayout.compute(
            displays: [d1, d2],
            focusedDisplayID: 1,
            cursorDisplayID: 1,
            mainImageWidth: 640,
            mainImageHeight: 400,
            stripHeight: 112,
            gap: 8
        )

        let mainImg = makeSolidImage(width: 640, height: 400, r: 20, g: 80, b: 220)   // solid blue
        let thumb1 = makeSolidImage(width: 160, height: 100, r: 30, g: 200, b: 60)   // solid green
        // Display 2 thumbnail intentionally omitted to verify gray placeholder.

        let result = try XCTUnwrap(
            MultiDisplayComposition.compose(
                mainImage: mainImg,
                layout: layout,
                thumbnails: [1: thumb1],
                jpegQuality: 0.8
            )
        )

        let composite = result.cgImage
        XCTAssertEqual(composite.width, 640)
        XCTAssertEqual(composite.height, 400 + 8 + 112)

        // 1. Top region (main view) contains blue pixels.
        let topPixel = readRGBA(from: composite, x: 320, y: 20)
        XCTAssertLessThan(topPixel.r, 40)
        XCTAssertEqual(Int(topPixel.g), 80, accuracy: 8)
        XCTAssertGreaterThan(topPixel.b, 200)

        let mainBottomPixel = readRGBA(from: composite, x: 320, y: 390)
        XCTAssertLessThan(mainBottomPixel.r, 40)
        XCTAssertGreaterThan(mainBottomPixel.b, 200)

        // 2. Gap region contains dark neutral background rgb(24, 26, 30).
        let gapPixel = readRGBA(from: composite, x: 320, y: 404)
        XCTAssertEqual(Int(gapPixel.r), 24, accuracy: 3)
        XCTAssertEqual(Int(gapPixel.g), 26, accuracy: 3)
        XCTAssertEqual(Int(gapPixel.b), 30, accuracy: 3)

        // 3. Slot 0 (cursor display, green thumbnail) interior is green.
        let slot0 = layout.thumbnails[0]
        XCTAssertEqual(slot0.displayID, 1)
        XCTAssertTrue(slot0.isCursorDisplay)
        let slot0Interior = readRGBA(from: composite, x: Int(slot0.slotRect.midX), y: Int(slot0.slotRect.midY))
        XCTAssertEqual(Int(slot0Interior.r), 30, accuracy: 5)
        XCTAssertEqual(Int(slot0Interior.g), 200, accuracy: 5)
        XCTAssertEqual(Int(slot0Interior.b), 60, accuracy: 5)

        // 4. Slot 0 border has crisp red outline rgb(239, 68, 68).
        let slot0LeftBorder = readRGBA(from: composite, x: Int(slot0.slotRect.minX), y: Int(slot0.slotRect.midY))
        XCTAssertEqual(Int(slot0LeftBorder.r), 239, accuracy: 5)
        XCTAssertEqual(Int(slot0LeftBorder.g), 68, accuracy: 5)
        XCTAssertEqual(Int(slot0LeftBorder.b), 68, accuracy: 5)

        let slot0TopBorder = readRGBA(from: composite, x: Int(slot0.slotRect.midX), y: Int(slot0.slotRect.minY))
        XCTAssertEqual(Int(slot0TopBorder.r), 239, accuracy: 5)
        XCTAssertEqual(Int(slot0TopBorder.g), 68, accuracy: 5)
        XCTAssertEqual(Int(slot0TopBorder.b), 68, accuracy: 5)

        // 5. Slot 1 (missing thumbnail) interior is neutral gray placeholder rgb(68, 72, 78).
        let slot1 = layout.thumbnails[1]
        XCTAssertEqual(slot1.displayID, 2)
        XCTAssertFalse(slot1.isCursorDisplay)
        let slot1Interior = readRGBA(from: composite, x: Int(slot1.slotRect.midX), y: Int(slot1.slotRect.midY))
        XCTAssertEqual(Int(slot1Interior.r), 68, accuracy: 5)
        XCTAssertEqual(Int(slot1Interior.g), 72, accuracy: 5)
        XCTAssertEqual(Int(slot1Interior.b), 78, accuracy: 5)

        // 6. Valid non-empty JPEG data decodes back to the exact composite dimensions.
        XCTAssertGreaterThan(result.jpegData.count, 100)
        XCTAssertEqual(result.jpegData[0], 0xFF)
        XCTAssertEqual(result.jpegData[1], 0xD8)
        let imgSource = try XCTUnwrap(CGImageSourceCreateWithData(result.jpegData as CFData, nil))
        let decoded = try XCTUnwrap(CGImageSourceCreateImageAtIndex(imgSource, 0, nil))
        XCTAssertEqual(decoded.width, 640)
        XCTAssertEqual(decoded.height, 520)
    }

    // MARK: - DisplayThumbnailSource

    func testThumbnailSourceThrottlingAndFocusedExclusion() async {
        let clock = LockedBox<TimeInterval>(100.0)
        let captureLog = LockedBox<[(CGDirectDisplayID, Int)]>([])

        let thumbImg = makeSolidImage(width: 140, height: 80, r: 90, g: 150, b: 210)
        let source = DisplayThumbnailSource(
            minRefreshInterval: 2.0,
            captureProvider: { displayID, maxWidth in
                captureLog.mutate { $0.append((displayID, maxWidth)) }
                return thumbImg
            },
            nowProvider: { clock.get() }
        )

        let d1 = DisplayDescriptor(displayID: 1, bounds: CGRect(x: 0, y: 0, width: 1512, height: 982), isMain: true)
        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080))

        // First refresh: focused display 1 is excluded; display 2 is captured.
        await source.refreshIfNeeded(displays: [d1, d2], excluding: 1, maxThumbWidth: 280)
        XCTAssertEqual(captureLog.get().count, 1)
        XCTAssertEqual(captureLog.get().first?.0, 2)
        XCTAssertEqual(captureLog.get().first?.1, 280)

        let cachedAfterFirst = source.cachedThumbnails(for: [1, 2])
        XCTAssertNil(cachedAfterFirst[1])
        XCTAssertNotNil(cachedAfterFirst[2])

        // Advance 1.0s (< minRefreshInterval 2.0s): throttled, no new capture.
        clock.set(101.0)
        await source.refreshIfNeeded(displays: [d1, d2], excluding: 1, maxThumbWidth: 280)
        XCTAssertEqual(captureLog.get().count, 1)

        // Advance to 102.5s (>= minRefreshInterval): captures display 2 again.
        clock.set(102.5)
        await source.refreshIfNeeded(displays: [d1, d2], excluding: 1, maxThumbWidth: 240)
        XCTAssertEqual(captureLog.get().count, 2)
        XCTAssertEqual(captureLog.get().last?.1, 240)
    }

    func testThumbnailSourceInFlightDeduplicationAndNonBlockingCacheRead() async {
        let entered = AsyncGate()
        let release = AsyncGate()
        let captureCount = LockedBox<Int>(0)

        let initialImg = makeSolidImage(width: 64, height: 40, r: 10, g: 20, b: 30)
        let refreshedImg = makeSolidImage(width: 128, height: 80, r: 200, g: 180, b: 40)

        let clock = LockedBox<TimeInterval>(10.0)
        let source = DisplayThumbnailSource(
            minRefreshInterval: 1.0,
            captureProvider: { _, _ in
                captureCount.mutate { $0 += 1 }
                entered.open()
                await release.wait()
                return refreshedImg
            },
            nowProvider: { clock.get() }
        )

        // Pre-seed cache with an older image and advance past throttle interval.
        source.storeThumbnail(initialImg, for: 2)
        clock.set(20.0)

        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080))

        let firstTask = Task {
            await source.refreshIfNeeded(displays: [d2], excluding: nil)
        }
        await entered.wait()

        // Non-blocking cache read returns immediately with pre-existing thumbnail while refresh is in flight.
        let snapshotDuringFlight = source.cachedThumbnails(for: [2])
        XCTAssertEqual(snapshotDuringFlight[2]?.width, 64)

        // Concurrent refresh for same display is deduplicated and returns immediately.
        await source.refreshIfNeeded(displays: [d2], excluding: nil)
        XCTAssertEqual(captureCount.get(), 1)

        // Release in-flight capture and verify updated thumbnail is stored.
        release.open()
        await firstTask.value

        XCTAssertEqual(captureCount.get(), 1)
        let snapshotAfter = source.cachedThumbnails(for: [2])
        XCTAssertEqual(snapshotAfter[2]?.width, 128)
    }

    func testThumbnailSourceInvalidateAllDropsStaleEpochResults() async {
        let entered = AsyncGate()
        let releaseFirst = AsyncGate()
        let callIndex = LockedBox<Int>(0)

        let staleImg = makeSolidImage(width: 100, height: 60, r: 255, g: 0, b: 0)
        let freshImg = makeSolidImage(width: 200, height: 120, r: 0, g: 255, b: 0)

        let source = DisplayThumbnailSource(
            minRefreshInterval: 5.0,
            captureProvider: { _, _ in
                let idx = callIndex.mutate { val -> Int in
                    val += 1
                    return val
                }
                if idx == 1 {
                    entered.open()
                    await releaseFirst.wait()
                    return staleImg
                }
                return freshImg
            },
            nowProvider: { 50.0 }
        )

        let d2 = DisplayDescriptor(displayID: 2, bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080))
        XCTAssertEqual(source.currentEpoch, 0)

        // Start capture at epoch 0 and pause mid-flight.
        let staleTask = Task {
            await source.refreshIfNeeded(displays: [d2], excluding: nil)
        }
        await entered.wait()

        // Display topology changes mid-capture -> invalidateAll bumps epoch to 1.
        source.invalidateAll()
        XCTAssertEqual(source.currentEpoch, 1)

        // Allow stale epoch-0 capture to finish; its result must be dropped.
        releaseFirst.open()
        await staleTask.value

        XCTAssertTrue(source.cachedThumbnails(for: [2]).isEmpty)

        // New capture at epoch 1 succeeds and populates the cache.
        await source.refreshIfNeeded(displays: [d2], excluding: nil)
        let cached = source.cachedThumbnails(for: [2])
        XCTAssertEqual(cached[2]?.width, 200)
        XCTAssertEqual(callIndex.get(), 2)
    }
}
