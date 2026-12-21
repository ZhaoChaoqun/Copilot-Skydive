import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

// MARK: - L0 Local Zero-Cost Perception: 16x16 Luma Grid, dHash & Motion Detection

/// Configuration for L0 local frame motion detection and noise-floor / cursor-blink filtering.
public struct MotionDetectorConfig: Equatable, Sendable {
    public let gridWidth: Int
    public let gridHeight: Int
    /// Per-block absolute luma delta (0...255) required to count a block as meaningfully changed.
    public let lumaDeltaThreshold: Int
    /// Minimum number of changed blocks required before reporting non-zero motion
    /// (filters blinking text carets, clock seconds, and subtle subpixel jitter).
    public let minChangedBlocks: Int

    public init(
        gridWidth: Int = 16,
        gridHeight: Int = 16,
        lumaDeltaThreshold: Int = 10,
        minChangedBlocks: Int = 4
    ) {
        self.gridWidth = max(2, gridWidth)
        self.gridHeight = max(2, gridHeight)
        self.lumaDeltaThreshold = max(1, min(255, lumaDeltaThreshold))
        self.minChangedBlocks = max(1, minChangedBlocks)
    }

    public static let `default` = MotionDetectorConfig()
}

/// Compact local perception fingerprint computed from a 16x16 luma grid and perceptual dHash.
public struct FrameFingerprint: Equatable, Sendable {
    public let gridWidth: Int
    public let gridHeight: Int
    /// Row-major `gridWidth * gridHeight` luma grid (0...255).
    public let lumaGrid: [UInt8]
    /// 256-bit horizontal + vertical difference hash over the 16x16 grid packed as 4 x UInt64 words.
    public let dHash: [UInt64]
    /// Compact 64-bit 8x8 dHash for quick structural inspection.
    public let dHash64: UInt64

    public init(
        gridWidth: Int,
        gridHeight: Int,
        lumaGrid: [UInt8],
        dHash: [UInt64],
        dHash64: UInt64
    ) {
        self.gridWidth = gridWidth
        self.gridHeight = gridHeight
        self.lumaGrid = lumaGrid
        self.dHash = dHash
        self.dHash64 = dHash64
    }

    /// Computes Hamming distance across the full multi-word dHash.
    public func dHashHammingDistance(to other: FrameFingerprint) -> Int {
        let count = min(dHash.count, other.dHash.count)
        var dist = 0
        for i in 0..<count {
            dist += (dHash[i] ^ other.dHash[i]).nonzeroBitCount
        }
        if dHash.count != other.dHash.count {
            dist += abs(dHash.count - other.dHash.count) * 64
        }
        return dist
    }

    /// Computes Hamming distance over the compact 64-bit dHash.
    public func dHash64HammingDistance(to other: FrameFingerprint) -> Int {
        (dHash64 ^ other.dHash64).nonzeroBitCount
    }
}

/// Block-level motion and structural diff metrics between two `FrameFingerprint` instances.
public struct FrameDiffMetrics: Equatable, Sendable {
    /// Mean absolute difference across all luma grid blocks (0.0...255.0).
    public let meanAbsoluteDiff: Double
    /// Maximum single-block absolute luma delta (0...255).
    public let maxBlockDelta: Int
    /// Number of blocks whose absolute luma delta met or exceeded `lumaDeltaThreshold`.
    public let changedBlocks: Int
    /// Total number of blocks in the grid (256 for 16x16).
    public let totalBlocks: Int
    /// Unfiltered fraction of blocks that exceeded `lumaDeltaThreshold` (0.0...1.0).
    public let rawChangedRatio: Double
    /// Effective changed ratio (0.0...1.0); returns 0.0 when noise/cursor-blink filter suppresses it.
    public let changedRatio: Double
    /// `true` when small localized deltas (`changedBlocks < minChangedBlocks`) were filtered as noise.
    public let isNoiseFiltered: Bool
    /// Hamming distance between 256-bit dHash signatures.
    public let dHashHammingDistance: Int
    /// Hamming distance between 64-bit dHash signatures.
    public let dHash64HammingDistance: Int

    public static let identical = FrameDiffMetrics(
        meanAbsoluteDiff: 0,
        maxBlockDelta: 0,
        changedBlocks: 0,
        totalBlocks: 256,
        rawChangedRatio: 0,
        changedRatio: 0,
        isNoiseFiltered: false,
        dHashHammingDistance: 0,
        dHash64HammingDistance: 0
    )

    public func exceeds(threshold: Double) -> Bool {
        changedRatio >= threshold
    }
}

/// L0 zero-cost local motion detector computing 16x16 luma grids, dHashes, block MAD,
/// and noise-filtered `changedRatio` directly from `CapturedFrame.thumbnail` or raw `CGImage`.
public struct FrameMotionDetector: Sendable {
    public let config: MotionDetectorConfig

    public init(config: MotionDetectorConfig = .default) {
        self.config = config
    }

    /// Computes a `FrameFingerprint` directly from `CapturedFrame.thumbnail` when available
    /// (avoiding CoreGraphics allocation), falling back to `frame.cgImage`.
    public func fingerprint(from frame: CapturedFrame) -> FrameFingerprint {
        let thumb = frame.thumbnail
        if thumb.count == 32 * 20 {
            return fingerprint(fromLuma: thumb, width: 32, height: 20)
        }
        if thumb.count == config.gridWidth * config.gridHeight {
            return fingerprint(fromLuma: thumb, width: config.gridWidth, height: config.gridHeight)
        }
        if !thumb.isEmpty {
            let side = max(1, Int(Double(thumb.count).squareRoot()))
            if side * side == thumb.count {
                return fingerprint(fromLuma: thumb, width: side, height: side)
            }
        }
        return fingerprint(from: frame.cgImage)
    }

    /// Computes a `FrameFingerprint` by downsampling a `CGImage` directly into a `gridWidth x gridHeight` grayscale grid.
    public func fingerprint(from cgImage: CGImage) -> FrameFingerprint {
        let w = config.gridWidth
        let h = config.gridHeight
        var grid = [UInt8](repeating: 0, count: w * h)
        if let cs = CGColorSpace(name: CGColorSpace.linearGray) {
            grid.withUnsafeMutableBytes { ptr in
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
                    ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                }
            }
        }
        return buildFingerprint(fromGrid: grid, width: w, height: h)
    }

    /// Computes a `FrameFingerprint` from an arbitrary row-major grayscale luma buffer (e.g., 32x20 `CapturedFrame.thumbnail`).
    public func fingerprint(fromLuma luma: [UInt8], width srcW: Int, height srcH: Int) -> FrameFingerprint {
        let dstW = config.gridWidth
        let dstH = config.gridHeight
        guard srcW > 0, srcH > 0, luma.count >= srcW * srcH else {
            return buildFingerprint(fromGrid: [UInt8](repeating: 0, count: dstW * dstH), width: dstW, height: dstH)
        }

        if srcW == dstW && srcH == dstH {
            return buildFingerprint(fromGrid: Array(luma.prefix(dstW * dstH)), width: dstW, height: dstH)
        }

        var grid = [UInt8](repeating: 0, count: dstW * dstH)
        for gy in 0..<dstH {
            let y0 = (gy * srcH) / dstH
            let y1 = max(y0 + 1, ((gy + 1) * srcH) / dstH)
            for gx in 0..<dstW {
                let x0 = (gx * srcW) / dstW
                let x1 = max(x0 + 1, ((gx + 1) * srcW) / dstW)
                var sum = 0
                var count = 0
                for sy in y0..<min(y1, srcH) {
                    let rowBase = sy * srcW
                    for sx in x0..<min(x1, srcW) {
                        sum += Int(luma[rowBase + sx])
                        count += 1
                    }
                }
                grid[gy * dstW + gx] = UInt8(clamping: count > 0 ? (sum / count) : 0)
            }
        }
        return buildFingerprint(fromGrid: grid, width: dstW, height: dstH)
    }

    /// Compares two fingerprints and computes MAD, dHash Hamming distance, and noise-filtered `changedRatio`.
    public func compare(_ a: FrameFingerprint, _ b: FrameFingerprint) -> FrameDiffMetrics {
        guard a.lumaGrid.count == b.lumaGrid.count, !a.lumaGrid.isEmpty else {
            let total = max(1, max(a.lumaGrid.count, b.lumaGrid.count))
            return FrameDiffMetrics(
                meanAbsoluteDiff: 255.0,
                maxBlockDelta: 255,
                changedBlocks: total,
                totalBlocks: total,
                rawChangedRatio: 1.0,
                changedRatio: 1.0,
                isNoiseFiltered: false,
                dHashHammingDistance: a.dHashHammingDistance(to: b),
                dHash64HammingDistance: a.dHash64HammingDistance(to: b)
            )
        }

        let total = a.lumaGrid.count
        var absSum = 0
        var maxDelta = 0
        var changedBlocks = 0
        let deltaThresh = config.lumaDeltaThreshold

        for i in 0..<total {
            let d = abs(Int(a.lumaGrid[i]) - Int(b.lumaGrid[i]))
            absSum += d
            if d > maxDelta { maxDelta = d }
            if d >= deltaThresh {
                changedBlocks += 1
            }
        }

        let mad = Double(absSum) / Double(total)
        let rawRatio = Double(changedBlocks) / Double(total)
        let noiseFiltered = changedBlocks > 0 && changedBlocks < config.minChangedBlocks
        let effectiveRatio = changedBlocks < config.minChangedBlocks ? 0.0 : rawRatio

        return FrameDiffMetrics(
            meanAbsoluteDiff: mad,
            maxBlockDelta: maxDelta,
            changedBlocks: changedBlocks,
            totalBlocks: total,
            rawChangedRatio: rawRatio,
            changedRatio: effectiveRatio,
            isNoiseFiltered: noiseFiltered,
            dHashHammingDistance: a.dHashHammingDistance(to: b),
            dHash64HammingDistance: a.dHash64HammingDistance(to: b)
        )
    }

    // MARK: - dHash computation

    private func buildFingerprint(fromGrid grid: [UInt8], width w: Int, height h: Int) -> FrameFingerprint {
        // Pack horizontal + row-boundary gradient bits across the full grid into 64-bit words.
        let totalBits = w * h
        let wordCount = max(1, (totalBits + 63) / 64)
        var words = [UInt64](repeating: 0, count: wordCount)

        var bitIdx = 0
        for y in 0..<h {
            let rowStart = y * w
            for x in 0..<w {
                let cur = grid[rowStart + x]
                let cmp: UInt8
                if x + 1 < w {
                    cmp = grid[rowStart + x + 1]
                } else {
                    // Right-edge bit compares vertically against the next row's edge pixel
                    let nextRow = ((y + 1) % h) * w
                    cmp = grid[nextRow + x]
                }
                if cur > cmp {
                    words[bitIdx / 64] |= (UInt64(1) << UInt64(bitIdx % 64))
                }
                bitIdx += 1
            }
        }

        // Also build a compact 8x8 64-bit dHash by pooling into 9x8 (or 8x8 adjacent) blocks.
        let dHash64 = computeDHash64(grid: grid, width: w, height: h)
        return FrameFingerprint(
            gridWidth: w,
            gridHeight: h,
            lumaGrid: grid,
            dHash: words,
            dHash64: dHash64
        )
    }

    private func computeDHash64(grid: [UInt8], width w: Int, height h: Int) -> UInt64 {
        guard w >= 2, h >= 2 else { return 0 }
        let sampleW = 9
        let sampleH = 8
        var small = [UInt8](repeating: 0, count: sampleW * sampleH)
        for sy in 0..<sampleH {
            let srcY = min(h - 1, (sy * h) / sampleH)
            for sx in 0..<sampleW {
                let srcX = min(w - 1, (sx * w) / sampleW)
                small[sy * sampleW + sx] = grid[srcY * w + srcX]
            }
        }
        var hash: UInt64 = 0
        var bit: UInt64 = 0
        for y in 0..<sampleH {
            let row = y * sampleW
            for x in 0..<8 {
                if small[row + x] > small[row + x + 1] {
                    hash |= (UInt64(1) << bit)
                }
                bit += 1
            }
        }
        return hash
    }
}

// MARK: - L0 Adaptive Post-Action Settle Tracker

/// Result of adaptive post-action UI settle tracking.
public struct SettleResult: Equatable, Sendable {
    public let screenChanged: Bool
    public let settled: Bool
    public let timedOut: Bool
    public let elapsedMs: Double
    public let pollCount: Int
    public let peakChangedRatio: Double
    public let finalFingerprint: FrameFingerprint?

    public init(
        screenChanged: Bool,
        settled: Bool,
        timedOut: Bool,
        elapsedMs: Double,
        pollCount: Int,
        peakChangedRatio: Double,
        finalFingerprint: FrameFingerprint?
    ) {
        self.screenChanged = screenChanged
        self.settled = settled
        self.timedOut = timedOut
        self.elapsedMs = elapsedMs
        self.pollCount = pollCount
        self.peakChangedRatio = peakChangedRatio
        self.finalFingerprint = finalFingerprint
    }
}

/// Polls frames at ~80-100ms intervals after a mutating desktop action, detects motion onset
/// (`changedRatio >= motionThreshold`), and resolves immediately once consecutive ticks
/// stabilize (`stableTicks >= requiredStableTicks`, ~160-180ms after animation stops)
/// subject to a hard cap (`defaultTimeoutMs = 900ms`).
public struct AdaptiveSettleTracker: Sendable {
    public let detector: FrameMotionDetector
    public let pollIntervalMs: Int
    public let motionThreshold: Double
    public let settleThreshold: Double
    public let requiredStableTicks: Int
    public let defaultTimeoutMs: Int

    public init(
        detector: FrameMotionDetector = FrameMotionDetector(),
        pollIntervalMs: Int = 85,
        motionThreshold: Double = 0.03,
        settleThreshold: Double = 0.015,
        requiredStableTicks: Int = 2,
        defaultTimeoutMs: Int = 900
    ) {
        self.detector = detector
        self.pollIntervalMs = max(5, pollIntervalMs)
        self.motionThreshold = max(0.005, motionThreshold)
        self.settleThreshold = max(0.001, settleThreshold)
        self.requiredStableTicks = max(1, requiredStableTicks)
        self.defaultTimeoutMs = max(50, defaultTimeoutMs)
    }

    public func waitUntilSettled(
        before: FrameFingerprint?,
        timeoutMs: Int? = nil,
        sleep: (@Sendable (UInt64) async -> Void)? = nil,
        now: (@Sendable () -> CFAbsoluteTime)? = nil,
        sampleProvider: @escaping @Sendable () async -> FrameFingerprint?
    ) async -> SettleResult {
        let clock = now ?? { CFAbsoluteTimeGetCurrent() }
        let sleeper = sleep ?? { ns in try? await Task.sleep(nanoseconds: ns) }
        let capMs = max(pollIntervalMs, timeoutMs ?? defaultTimeoutMs)
        let start = clock()

        guard let before else {
            await sleeper(UInt64(pollIntervalMs) * 1_000_000)
            let sample = await sampleProvider()
            return SettleResult(
                screenChanged: true,
                settled: true,
                timedOut: false,
                elapsedMs: max(0, (clock() - start) * 1000.0),
                pollCount: 1,
                peakChangedRatio: 1.0,
                finalFingerprint: sample
            )
        }

        let deadline = start + Double(capMs) / 1000.0
        var motionDetected = false
        var prev = before
        var stableTicks = 0
        var pollCount = 0
        var peakRatio = 0.0

        while !Task.isCancelled {
            let remainingSec = deadline - clock()
            if remainingSec <= 0 {
                break
            }
            let waitSec = min(Double(pollIntervalMs) / 1000.0, remainingSec)
            await sleeper(UInt64(max(1, Int64((waitSec * 1_000_000_000.0).rounded()))))
            if Task.isCancelled {
                break
            }

            pollCount += 1
            guard let cur = await sampleProvider() else {
                continue
            }

            let diffFromBefore = detector.compare(before, cur)
            if diffFromBefore.changedRatio > peakRatio {
                peakRatio = diffFromBefore.changedRatio
            }

            if !motionDetected {
                if diffFromBefore.changedRatio >= motionThreshold {
                    motionDetected = true
                    prev = cur
                    stableTicks = 0
                }
            } else {
                let stepDiff = detector.compare(prev, cur)
                if stepDiff.changedRatio < settleThreshold {
                    stableTicks += 1
                    prev = cur
                    if stableTicks >= requiredStableTicks {
                        return SettleResult(
                            screenChanged: true,
                            settled: true,
                            timedOut: false,
                            elapsedMs: max(0, (clock() - start) * 1000.0),
                            pollCount: pollCount,
                            peakChangedRatio: peakRatio,
                            finalFingerprint: cur
                        )
                    }
                } else {
                    stableTicks = 0
                    prev = cur
                }
            }
        }

        return SettleResult(
            screenChanged: motionDetected,
            settled: false,
            timedOut: !Task.isCancelled,
            elapsedMs: max(0, (clock() - start) * 1000.0),
            pollCount: pollCount,
            peakChangedRatio: peakRatio,
            finalFingerprint: prev
        )
    }
}

// MARK: - L0 / L1 Compact Screen Context Text Radar

/// Snapshot of foreground app, active window, focused UI element, and cursor coordinates
/// used to produce ultra-compact 1-line `[UI]` radar hints (~20-30 tokens, zero image bytes).
public struct ScreenContextSnapshot: Equatable, Sendable {
    public let appName: String
    public let windowTitle: String?
    public let focusedElement: String?
    public let cursorPoint: CGPoint?

    public init(
        appName: String,
        windowTitle: String? = nil,
        focusedElement: String? = nil,
        cursorPoint: CGPoint? = nil
    ) {
        self.appName = appName
        self.windowTitle = windowTitle
        self.focusedElement = focusedElement
        self.cursorPoint = cursorPoint
    }

    /// Structural key used for deduplication: changes on frontmost app, active window title,
    /// or major focused UI element transitions, ignoring minor cursor jitter.
    public var structuralKey: String {
        let app = Self.cleanComponent(appName, maxLen: 40)
        let win = Self.cleanComponent(windowTitle ?? "", maxLen: 48)
        let focus = Self.cleanComponent(focusedElement ?? "", maxLen: 40)
        return "\(app.lowercased())|\(win.lowercased())|\(focus.lowercased())"
    }

    /// Formats the 1-line compact radar string (~20-30 tokens), e.g.:
    /// `[UI] Microsoft Teams | Window: Calendar | Focus: 周四 12/24 | Cursor(812,420)`
    public func formatOneLine() -> String {
        let app = Self.cleanComponent(appName, maxLen: 40)
        var parts: [String] = ["[UI] \(app.isEmpty ? "Unknown" : app)"]

        if let winRaw = windowTitle {
            let win = Self.cleanComponent(winRaw, maxLen: 48)
            if !win.isEmpty {
                parts.append("Window: \(win)")
            }
        }
        if let focusRaw = focusedElement {
            let focus = Self.cleanComponent(focusRaw, maxLen: 40)
            if !focus.isEmpty {
                parts.append("Focus: \(focus)")
            }
        }
        if let pt = cursorPoint {
            parts.append("Cursor(\(Int(pt.x.rounded())),\(Int(pt.y.rounded())))")
        }
        return parts.joined(separator: " | ")
    }

    fileprivate static func cleanComponent(_ raw: String, maxLen: Int) -> String {
        let collapsed = raw
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLen else { return collapsed }
        return String(collapsed.prefix(max(1, maxLen - 1))) + "…"
    }
}

/// Stateful deduplicator and live macOS collector for L1 `[UI]` 1-line text radar hints.
public struct ScreenContextSummary: Sendable {
    public private(set) var lastStructuralKey: String?
    public private(set) var lastEmittedLine: String?

    public init() {}

    /// Formats a snapshot without deduplication.
    public static func format(_ snapshot: ScreenContextSnapshot) -> String {
        snapshot.formatOneLine()
    }

    /// Rough token estimate (~4 ASCII chars or ~1.5 CJK chars per token) for telemetry & unit tests.
    public static func approximateTokenCount(_ text: String) -> Int {
        guard !text.isEmpty else { return 0 }
        var units = 0.0
        for scalar in text.unicodeScalars {
            if scalar.value >= 0x2E80 {
                units += 0.75
            } else {
                units += 0.25
            }
        }
        return max(1, Int(ceil(units)))
    }

    /// Returns the formatted 1-line `[UI]` summary if app/window/focus changed since the last emission,
    /// or `nil` when unchanged (preventing redundant token emission).
    public mutating func emitIfChanged(_ snapshot: ScreenContextSnapshot) -> String? {
        let key = snapshot.structuralKey
        if key == lastStructuralKey {
            return nil
        }
        lastStructuralKey = key
        let line = snapshot.formatOneLine()
        lastEmittedLine = line
        return line
    }

    /// Clears deduplication state (e.g., after session reconnect or compaction).
    public mutating func reset() {
        lastStructuralKey = nil
        lastEmittedLine = nil
    }

    /// Collects a lightweight live snapshot from macOS (frontmost external app, active window title,
    /// focused AX control label excluding password fields, and current cursor point).
    public static func captureLiveSnapshot() -> ScreenContextSnapshot {
        let front = AXInspector.shared.frontmostApp()
        let cursor = CGEvent(source: nil)?.location

        var windowTitle: String?
        var focusedLabel: String?

        if front.pid > 0 && AXIsProcessTrusted() {
            let appEl = AXUIElementCreateApplication(front.pid)
            if let winEl = copyAXElement(appEl, kAXFocusedWindowAttribute) ?? copyAXElement(appEl, kAXMainWindowAttribute) {
                windowTitle = copyAXString(winEl, kAXTitleAttribute)
            }
            if let focusEl = copyAXElement(appEl, kAXFocusedUIElementAttribute) {
                let subrole = copyAXString(focusEl, kAXSubroleAttribute) ?? ""
                if subrole != "AXSecureTextField" {
                    let candidates = [
                        copyAXString(focusEl, kAXTitleAttribute),
                        copyAXString(focusEl, kAXDescriptionAttribute),
                        copyAXString(focusEl, kAXPlaceholderValueAttribute),
                        copyAXString(focusEl, kAXValueAttribute)
                    ]
                    focusedLabel = candidates
                        .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .first(where: { !$0.isEmpty && $0.count <= 120 })
                }
            }
        }

        if (windowTitle ?? "").isEmpty && front.pid > 0 {
            windowTitle = AXInspector.shared.listWindows()
                .first(where: { $0.pid == front.pid && !$0.title.isEmpty })?.title
        }

        return ScreenContextSnapshot(
            appName: front.name,
            windowTitle: windowTitle,
            focusedElement: focusedLabel,
            cursorPoint: cursor
        )
    }

    private static func copyAXElement(_ el: AXUIElement, _ attr: String) -> AXUIElement? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
              let v = val,
              CFGetTypeID(v) == AXUIElementGetTypeID() else {
            return nil
        }
        return (v as! AXUIElement)
    }

    private static func copyAXString(_ el: AXUIElement, _ attr: String) -> String? {
        var val: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &val) == .success,
              let v = val else {
            return nil
        }
        if let s = v as? String { return s }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }
}
