import Foundation

public final class ResponsesRateLimitGate: @unchecked Sendable {
    public static let shared = ResponsesRateLimitGate()
    public static let cooldownSeconds: TimeInterval = 35
    public static let maxCooldownSeconds: TimeInterval = 120
    private static let retryHintRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(?:retry|try\s+again)\s+(?:after|in)\s+([0-9]+(?:\.[0-9]+)?)\s*(ms|milliseconds?|s|sec|secs|seconds?)\b"#
    )
    private static let durationTokenRegex = try? NSRegularExpression(
        pattern: #"(?i)([0-9]+(?:\.[0-9]+)?)\s*(ms|h|m|s)"#
    )
    private let lock = NSLock()
    private let clock: @Sendable () -> TimeInterval
    private var deadline: TimeInterval = 0

    public init(clock: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.clock = clock
    }

    public static func resolveDefault(_ override: ResponsesRateLimitGate?) -> ResponsesRateLimitGate {
        override ?? (TelemetryLogger.isRunningUnderXCTest ? ResponsesRateLimitGate() : .shared)
    }

    public var remaining: TimeInterval {
        let now = clock()
        return lock.withLock { max(0, deadline - now) }
    }

    public var isCoolingDown: Bool { remaining > 0 }

    public func arm(retryAfter: TimeInterval? = nil) {
        let now = clock()
        let requested = retryAfter.flatMap { $0.isFinite ? $0 : nil } ?? Self.cooldownSeconds
        let duration = min(Self.maxCooldownSeconds, max(Self.cooldownSeconds, requested))
        lock.withLock {
            deadline = max(deadline, now + duration)
        }
    }

    static func retryAfter(_ response: HTTPURLResponse?, message: String? = nil) -> TimeInterval? {
        var candidates: [TimeInterval] = []
        if let response {
            for header in ["retry-after-ms", "x-ms-retry-after-ms"] {
                if let ms = response.value(forHTTPHeaderField: header).flatMap(Double.init) {
                    candidates.append(ms / 1000)
                }
            }
            if let resetTokens = response.value(forHTTPHeaderField: "x-ratelimit-reset-tokens"),
               let seconds = parseDuration(resetTokens) {
                candidates.append(seconds)
            }
            if let raw = response.value(forHTTPHeaderField: "Retry-After") {
                if let seconds = Double(raw) {
                    candidates.append(seconds)
                } else {
                    let formatter = DateFormatter()
                    formatter.locale = Locale(identifier: "en_US_POSIX")
                    formatter.timeZone = TimeZone(secondsFromGMT: 0)
                    formatter.dateFormat = "EEE',' dd MMM yyyy HH':'mm':'ss z"
                    if let seconds = formatter.date(from: raw)?.timeIntervalSinceNow {
                        candidates.append(seconds)
                    }
                }
            }
        }
        if let message, !message.isEmpty, let regex = retryHintRegex {
            let range = NSRange(message.startIndex..., in: message)
            if let match = regex.firstMatch(in: message, range: range),
               let valueRange = Range(match.range(at: 1), in: message),
               let unitRange = Range(match.range(at: 2), in: message),
               let value = Double(message[valueRange]) {
                let unit = message[unitRange].lowercased()
                candidates.append(unit.hasPrefix("ms") || unit.hasPrefix("milli") ? value / 1000 : value)
            }
        }
        return candidates.filter { $0.isFinite && $0 >= 0 }.max()
    }

    private static func parseDuration(_ raw: String) -> TimeInterval? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let seconds = Double(trimmed) { return seconds }
        guard let regex = durationTokenRegex else { return nil }
        let fullRange = NSRange(trimmed.startIndex..., in: trimmed)
        let matches = regex.matches(in: trimmed, range: fullRange)
        guard !matches.isEmpty else { return nil }
        var total: TimeInterval = 0
        var consumed = 0
        for match in matches {
            consumed += match.range.length
            guard let valRange = Range(match.range(at: 1), in: trimmed),
                  let unitRange = Range(match.range(at: 2), in: trimmed),
                  let val = Double(trimmed[valRange]) else { return nil }
            switch trimmed[unitRange].lowercased() {
            case "ms": total += val / 1000
            case "s": total += val
            case "m": total += val * 60
            case "h": total += val * 3600
            default: return nil
            }
        }
        let nonSpaceLen = trimmed.filter { !$0.isWhitespace }.utf16.count
        return consumed == nonSpaceLen ? total : nil
    }

    static func isRateLimit(_ message: String) -> Bool {
        message.localizedCaseInsensitiveContains("rate_limit_exceeded")
            || message.localizedCaseInsensitiveContains("too many requests")
            || message.localizedCaseInsensitiveContains("exceeded token rate limit")
    }
}
