import CoreGraphics
import Foundation

/// A single axis coordinate expressed in model video-frame pixels, `0.0...1.0` normalized ratio,
/// or a signed relative offset from the current pointer position.
public enum CoordinateValue: Equatable, Sendable {
    /// Coordinate in model video-frame pixel space (e.g. `640`, `360`).
    case pixel(Double)
    /// Normalized display ratio in `0.0...1.0` (e.g. `0.5`, `0.25`, `1.0`, or `50%`).
    case normalized(Double)
    /// Signed relative delta (leading `+` or `-`, e.g. `+20`, `-15.5`, `+0.05`) in frame-pixel units from the current cursor.
    case relative(Double)
}

/// Parsed `(x, y)` coordinate specification supporting pixel, normalized ratio, percentage, and relative tokens.
public struct CoordinateSpec: Equatable, Sendable {
    public let x: CoordinateValue
    public let y: CoordinateValue

    public init(x: CoordinateValue, y: CoordinateValue) {
        self.x = x
        self.y = y
    }

    /// Parses separate X and Y coordinate tokens with pair-aware disambiguation:
    /// - Leading `+` / `-` -> `.relative`
    /// - Trailing `%` -> `.normalized(value / 100.0)`
    /// - Decimal point with value in `0.0...1.0` (e.g. `0.0`, `0.5`, `0.95`, `1.0`) -> `.normalized`
    /// - Integer `>= 2` or float `> 1.0` -> `.pixel`
    /// - Integer `0` or `1` -> `.normalized` when paired with an explicitly normalized ratio (`0.0...1.0` or `%`),
    ///   otherwise `.pixel` (so `0,0` works as top-left pixel and `0,0.5` / `1,0.5` work as normalized).
    public static func parse(xToken: String, yToken: String) -> CoordinateSpec? {
        guard let parsedX = classifyToken(xToken),
              let parsedY = classifyToken(yToken) else {
            return nil
        }

        let xIsExplicitNormalized = parsedX.isExplicitNormalized
        let yIsExplicitNormalized = parsedY.isExplicitNormalized

        let resolvedX = parsedX.resolve(partnerIsNormalized: yIsExplicitNormalized)
        let resolvedY = parsedY.resolve(partnerIsNormalized: xIsExplicitNormalized)
        return CoordinateSpec(x: resolvedX, y: resolvedY)
    }

    /// Parses a comma-separated coordinate pair such as `"640,360"`, `"0.5,0.25"`, `"50%,25%"`, or `"+20,-10"`.
    /// Optional matching outer parentheses `(...)` or brackets `[...]` are tolerated.
    public static func parsePair(_ raw: String) -> CoordinateSpec? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if (trimmed.hasPrefix("(") && trimmed.hasSuffix(")")) ||
           (trimmed.hasPrefix("[") && trimmed.hasSuffix("]")) {
            trimmed = String(trimmed.dropFirst().dropLast())
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        return parse(xToken: String(parts[0]), yToken: String(parts[1]))
    }

    /// Convenience converter for raw numeric JSON tool arguments (`Double` values without token formatting).
    /// Treats a pair in `0.0...1.0` with at least one strictly fractional axis (`0 < v < 1`) as `.normalized`,
    /// and otherwise as `.pixel`.
    public static func fromNumbers(x: Double, y: Double) -> CoordinateSpec? {
        guard x.isFinite, y.isFinite else { return nil }
        let bothInUnit = (0.0...1.0).contains(x) && (0.0...1.0).contains(y)
        let hasFractionalUnit = (x > 0.0 && x < 1.0) || (y > 0.0 && y < 1.0)
        if bothInUnit && hasFractionalUnit {
            return CoordinateSpec(x: .normalized(x), y: .normalized(y))
        }
        return CoordinateSpec(x: .pixel(x), y: .pixel(y))
    }

    // MARK: - Token Classification

    private enum ClassifiedToken {
        case relative(Double)
        case normalizedExplicit(Double)
        case pixelExplicit(Double)
        case ambiguousZeroOrOne(Double)

        var isExplicitNormalized: Bool {
            if case .normalizedExplicit = self { return true }
            return false
        }

        func resolve(partnerIsNormalized: Bool) -> CoordinateValue {
            switch self {
            case .relative(let delta):
                return .relative(delta)
            case .normalizedExplicit(let ratio):
                return .normalized(ratio)
            case .pixelExplicit(let px):
                return .pixel(px)
            case .ambiguousZeroOrOne(let val):
                return partnerIsNormalized ? .normalized(val) : .pixel(val)
            }
        }
    }

    private static func classifyToken(_ raw: String) -> ClassifiedToken? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        // 1. Leading '+' or '-' -> relative delta
        if token.hasPrefix("+") || token.hasPrefix("-") {
            guard !token.hasSuffix("%"),
                  let val = parseFiniteDecimal(token) else {
                return nil
            }
            return .relative(normalizeZero(val))
        }

        // 2. Trailing '%' -> normalized ratio (val / 100)
        if token.hasSuffix("%") {
            let numberPart = String(token.dropLast()).trimmingCharacters(in: .whitespaces)
            guard !numberPart.isEmpty,
                  !numberPart.hasPrefix("+"),
                  !numberPart.hasPrefix("-"),
                  let percent = parseFiniteDecimal(numberPart),
                  percent >= 0.0 else {
                return nil
            }
            return .normalizedExplicit(normalizeZero(percent / 100.0))
        }

        // 3. Unsigned numeric literal
        guard let val = parseFiniteDecimal(token), val >= 0.0 else {
            return nil
        }

        if token.contains(".") {
            if val <= 1.0 {
                return .normalizedExplicit(normalizeZero(val))
            }
            return .pixelExplicit(val)
        }

        if val == 0.0 || val == 1.0 {
            return .ambiguousZeroOrOne(normalizeZero(val))
        }

        return .pixelExplicit(val)
    }

    /// Parses a finite base-10 floating-point literal, rejecting hex floats (`0x...`), `nan`, and `inf`.
    private static func parseFiniteDecimal(_ token: String) -> Double? {
        guard !token.isEmpty else { return nil }
        var hasDigit = false
        var dotCount = 0

        for (offset, ch) in token.enumerated() {
            if offset == 0 && (ch == "+" || ch == "-") {
                continue
            }
            if ch >= "0" && ch <= "9" {
                hasDigit = true
            } else if ch == "." {
                dotCount += 1
                if dotCount > 1 { return nil }
            } else {
                return nil
            }
        }

        guard hasDigit, let value = Double(token), value.isFinite else {
            return nil
        }
        return value
    }

    private static func normalizeZero(_ value: Double) -> Double {
        value == 0.0 ? 0.0 : value
    }
}

/// Geometry mapping between the model's video-frame pixel space and macOS CoreGraphics global display bounds (in points).
public struct DisplayCoordinateSpace: Equatable, Sendable {
    public let frameWidth: Double
    public let frameHeight: Double
    public let screenBounds: CGRect

    public init(frameWidth: Double, frameHeight: Double, screenBounds: CGRect) {
        self.frameWidth = frameWidth
        self.frameHeight = frameHeight
        self.screenBounds = screenBounds
    }

    public init(geometry: DisplayGeometry) {
        self.frameWidth = Double(geometry.imageWidth)
        self.frameHeight = Double(geometry.imageHeight)
        self.screenBounds = geometry.screenRect
    }

    /// Screen points per video-frame pixel along X.
    public var scaleX: Double {
        screenBounds.standardized.size.width / max(1.0, frameWidth)
    }

    /// Screen points per video-frame pixel along Y.
    public var scaleY: Double {
        screenBounds.standardized.size.height / max(1.0, frameHeight)
    }

    /// Center point of `screenBounds` in CoreGraphics global coordinates.
    public var center: CGPoint {
        let std = screenBounds.standardized
        return CGPoint(x: std.midX, y: std.midY)
    }
}

/// Validation errors returned by `CoordinateResolver.resolveStrict(_:in:currentCursor:)`
/// when absolute coordinates fall outside the captured image frame or a relative offset exits display bounds.
public enum CoordinateValidationError: LocalizedError, Equatable, Sendable {
    case outOfFrameBounds(x: Double, y: Double, frameWidth: Double, frameHeight: Double)
    case outOfDisplayBounds(x: Double, y: Double, bounds: CGRect)

    public var errorDescription: String? {
        switch self {
        case .outOfFrameBounds(let x, let y, let fw, let fh):
            return "Coordinates (\(Int(x.rounded())), \(Int(y.rounded()))) fall outside captured frame bounds (0...\(Int(fw.rounded())) x 0...\(Int(fh.rounded())))."
        case .outOfDisplayBounds(let x, let y, let b):
            return "Target pointer position (\(Int(x.rounded())), \(Int(y.rounded()))) exits display bounds (\(Int(b.minX))...\(Int(b.maxX)) x \(Int(b.minY))...\(Int(b.maxY)))."
        }
    }
}

/// Universal coordinate resolver unifying model video-frame pixels, `0.0...1.0` normalized ratios,
/// and `+/-` relative pointer deltas into CoreGraphics global display points (and reverse mappings).
public enum CoordinateResolver {
    /// Strictly resolves a `CoordinateSpec` into a global CoreGraphics display point, returning an error
    /// whenever absolute coordinates exceed the captured frame or a relative offset exits `space.screenBounds`.
    public static func resolveStrict(
        _ spec: CoordinateSpec,
        in space: DisplayCoordinateSpace,
        currentCursor: CGPoint? = nil
    ) -> Result<CGPoint, CoordinateValidationError> {
        let bounds = space.screenBounds.standardized
        let safeFrameW = max(1.0, space.frameWidth)
        let safeFrameH = max(1.0, space.frameHeight)
        let baseCursor = currentCursor ?? CGPoint(x: bounds.midX, y: bounds.midY)

        switch spec.x {
        case .pixel(let px):
            guard px.isFinite, px >= 0.0, px <= safeFrameW else {
                let pyDisplay: Double = {
                    switch spec.y {
                    case .pixel(let py): return py
                    case .normalized(let ny): return ny * safeFrameH
                    case .relative(let dy): return dy
                    }
                }()
                return .failure(.outOfFrameBounds(x: px, y: pyDisplay, frameWidth: safeFrameW, frameHeight: safeFrameH))
            }
        case .normalized(let nx):
            guard nx.isFinite, nx >= 0.0, nx <= 1.0 else {
                return .failure(.outOfFrameBounds(x: nx * safeFrameW, y: 0, frameWidth: safeFrameW, frameHeight: safeFrameH))
            }
        case .relative(let dx):
            guard dx.isFinite else {
                return .failure(.outOfDisplayBounds(x: dx, y: baseCursor.y, bounds: bounds))
            }
        }

        switch spec.y {
        case .pixel(let py):
            guard py.isFinite, py >= 0.0, py <= safeFrameH else {
                let pxDisplay: Double = {
                    switch spec.x {
                    case .pixel(let px): return px
                    case .normalized(let nx): return nx * safeFrameW
                    case .relative(let dx): return dx
                    }
                }()
                return .failure(.outOfFrameBounds(x: pxDisplay, y: py, frameWidth: safeFrameW, frameHeight: safeFrameH))
            }
        case .normalized(let ny):
            guard ny.isFinite, ny >= 0.0, ny <= 1.0 else {
                return .failure(.outOfFrameBounds(x: 0, y: ny * safeFrameH, frameWidth: safeFrameW, frameHeight: safeFrameH))
            }
        case .relative(let dy):
            guard dy.isFinite else {
                return .failure(.outOfDisplayBounds(x: baseCursor.x, y: dy, bounds: bounds))
            }
        }

        let rawX: Double
        switch spec.x {
        case .pixel(let px):
            rawX = bounds.origin.x + (px / safeFrameW) * bounds.size.width
        case .normalized(let nx):
            rawX = bounds.origin.x + nx * bounds.size.width
        case .relative(let dx):
            rawX = baseCursor.x + dx * (bounds.size.width / safeFrameW)
        }

        let rawY: Double
        switch spec.y {
        case .pixel(let py):
            rawY = bounds.origin.y + (py / safeFrameH) * bounds.size.height
        case .normalized(let ny):
            rawY = bounds.origin.y + ny * bounds.size.height
        case .relative(let dy):
            rawY = baseCursor.y + dy * (bounds.size.height / safeFrameH)
        }

        let eps = 0.5
        guard rawX.isFinite, rawY.isFinite,
              rawX >= bounds.minX - eps, rawX <= bounds.maxX + eps,
              rawY >= bounds.minY - eps, rawY <= bounds.maxY + eps else {
            return .failure(.outOfDisplayBounds(x: rawX, y: rawY, bounds: bounds))
        }

        let clampedX = clamp(rawX, min: bounds.minX, max: bounds.maxX, fallback: bounds.midX)
        let clampedY = clamp(rawY, min: bounds.minY, max: bounds.maxY, fallback: bounds.midY)
        return .success(CGPoint(x: clampedX, y: clampedY))
    }

    /// Resolves a `CoordinateSpec` into a global CoreGraphics display point clamped inside `space.screenBounds`.
    /// When a relative delta is specified and `currentCursor` is `nil`, falls back to the center of `space.screenBounds`.
    public static func resolve(
        _ spec: CoordinateSpec,
        in space: DisplayCoordinateSpace,
        currentCursor: CGPoint? = nil
    ) -> CGPoint {
        let bounds = space.screenBounds.standardized
        let safeFrameW = max(1.0, space.frameWidth)
        let safeFrameH = max(1.0, space.frameHeight)
        let baseCursor = currentCursor ?? CGPoint(x: bounds.midX, y: bounds.midY)

        let rawX: Double
        switch spec.x {
        case .pixel(let px):
            rawX = bounds.origin.x + (px / safeFrameW) * bounds.size.width
        case .normalized(let nx):
            rawX = bounds.origin.x + nx * bounds.size.width
        case .relative(let dx):
            rawX = baseCursor.x + dx * (bounds.size.width / safeFrameW)
        }

        let rawY: Double
        switch spec.y {
        case .pixel(let py):
            rawY = bounds.origin.y + (py / safeFrameH) * bounds.size.height
        case .normalized(let ny):
            rawY = bounds.origin.y + ny * bounds.size.height
        case .relative(let dy):
            rawY = baseCursor.y + dy * (bounds.size.height / safeFrameH)
        }

        let clampedX = clamp(rawX, min: bounds.minX, max: bounds.maxX, fallback: bounds.midX)
        let clampedY = clamp(rawY, min: bounds.minY, max: bounds.maxY, fallback: bounds.midY)
        return CGPoint(x: clampedX, y: clampedY)
    }

    /// Maps a global CoreGraphics display point back into the model's video-frame pixel coordinates.
    public static func cgPointToFramePixel(
        _ point: CGPoint,
        in space: DisplayCoordinateSpace
    ) -> CGPoint {
        let bounds = space.screenBounds.standardized
        guard bounds.size.width > 0.0, bounds.size.height > 0.0 else {
            return .zero
        }
        let fx = ((point.x - bounds.origin.x) / bounds.size.width) * space.frameWidth
        let fy = ((point.y - bounds.origin.y) / bounds.size.height) * space.frameHeight
        return CGPoint(x: fx, y: fy)
    }

    /// Maps a global CoreGraphics display point back into `0.0...1.0` normalized coordinates relative to `space.screenBounds`.
    public static func cgPointToNormalized(
        _ point: CGPoint,
        in space: DisplayCoordinateSpace
    ) -> CGPoint {
        let bounds = space.screenBounds.standardized
        guard bounds.size.width > 0.0, bounds.size.height > 0.0 else {
            return .zero
        }
        let nx = (point.x - bounds.origin.x) / bounds.size.width
        let ny = (point.y - bounds.origin.y) / bounds.size.height
        return CGPoint(x: nx, y: ny)
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double, fallback: Double) -> Double {
        guard value.isFinite else {
            return fallback
        }
        if value < lower { return lower }
        if value > upper { return upper }
        return value
    }
}
