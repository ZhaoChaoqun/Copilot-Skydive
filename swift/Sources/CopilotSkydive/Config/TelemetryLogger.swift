import Foundation

/// StarDive 6-clock speed baseline milestones for a single user turn.
public enum LatencyClock: String, CaseIterable, Codable, Sendable {
    case endpoint
    case feedback
    case pointer
    case action
    case answer
    case done
}

/// Per-turn 6-clock latency breakdown and multimodal resource counters.
public struct TurnClockMetrics: Codable, Equatable, Sendable {
    public let turn: Int
    public let source: String
    public var prompt: String?
    public var frontmostApp: String?
    public var startedAtVideoOffsetSec: Double

    public var endpointMs: Double?
    public var feedbackMs: Double?
    public var pointerMs: Double?
    public var actionMs: Double?
    public var answerMs: Double?
    public var doneMs: Double?

    public var clockVideoOffsets: [String: Double]
    public var framesToModel: Int
    public var toolCallsCount: Int
    public var status: String
    public var interrupted: Bool
    public var error: String?

    enum CodingKeys: String, CodingKey {
        case turn
        case source
        case prompt
        case frontmostApp = "frontmost_app"
        case startedAtVideoOffsetSec = "started_at_video_offset_sec"
        case endpointMs = "endpoint_ms"
        case feedbackMs = "feedback_ms"
        case pointerMs = "pointer_ms"
        case actionMs = "action_ms"
        case answerMs = "answer_ms"
        case doneMs = "done_ms"
        case clockVideoOffsets = "clock_video_offsets"
        case framesToModel = "frames_to_model"
        case toolCallsCount = "tool_calls_count"
        case status
        case interrupted
        case error
    }

    public init(
        turn: Int,
        source: String,
        prompt: String? = nil,
        frontmostApp: String? = nil,
        startedAtVideoOffsetSec: Double = 0,
        endpointMs: Double? = nil,
        feedbackMs: Double? = nil,
        pointerMs: Double? = nil,
        actionMs: Double? = nil,
        answerMs: Double? = nil,
        doneMs: Double? = nil,
        clockVideoOffsets: [String: Double] = [:],
        framesToModel: Int = 0,
        toolCallsCount: Int = 0,
        status: String = "in_progress",
        interrupted: Bool = false,
        error: String? = nil
    ) {
        self.turn = turn
        self.source = source
        self.prompt = prompt
        self.frontmostApp = frontmostApp
        self.startedAtVideoOffsetSec = startedAtVideoOffsetSec
        self.endpointMs = endpointMs
        self.feedbackMs = feedbackMs
        self.pointerMs = pointerMs
        self.actionMs = actionMs
        self.answerMs = answerMs
        self.doneMs = doneMs
        self.clockVideoOffsets = clockVideoOffsets
        self.framesToModel = framesToModel
        self.toolCallsCount = toolCallsCount
        self.status = status
        self.interrupted = interrupted
        self.error = error
    }

    public func value(for clock: LatencyClock) -> Double? {
        switch clock {
        case .endpoint: return endpointMs
        case .feedback: return feedbackMs
        case .pointer: return pointerMs
        case .action: return actionMs
        case .answer: return answerMs
        case .done: return doneMs
        }
    }

    public func clocksDictionary() -> [String: Any] {
        var out: [String: Any] = [:]
        if let v = endpointMs { out["endpoint_ms"] = v }
        if let v = feedbackMs { out["feedback_ms"] = v }
        if let v = pointerMs { out["pointer_ms"] = v }
        if let v = actionMs { out["action_ms"] = v }
        if let v = answerMs { out["answer_ms"] = v }
        if let v = doneMs { out["done_ms"] = v }
        return out
    }
}

/// Aggregated percentile/average summary for one latency clock across a session.
public struct ClockStatSummary: Codable, Equatable, Sendable {
    public let count: Int
    public let p50Ms: Double?
    public let p90Ms: Double?
    public let p95Ms: Double?
    public let avgMs: Double?
    public let minMs: Double?
    public let maxMs: Double?
    public let lastMs: Double?

    enum CodingKeys: String, CodingKey {
        case count
        case p50Ms = "p50_ms"
        case p90Ms = "p90_ms"
        case p95Ms = "p95_ms"
        case avgMs = "avg_ms"
        case minMs = "min_ms"
        case maxMs = "max_ms"
        case lastMs = "last_ms"
    }

    public static func compute(from samples: [Double]) -> ClockStatSummary {
        guard !samples.isEmpty else {
            return ClockStatSummary(count: 0, p50Ms: nil, p90Ms: nil, p95Ms: nil, avgMs: nil, minMs: nil, maxMs: nil, lastMs: nil)
        }
        let sorted = samples.sorted()
        let avg = samples.reduce(0.0, +) / Double(samples.count)
        return ClockStatSummary(
            count: samples.count,
            p50Ms: round1(percentile(sorted, p: 0.50)),
            p90Ms: round1(percentile(sorted, p: 0.90)),
            p95Ms: round1(percentile(sorted, p: 0.95)),
            avgMs: round1(avg),
            minMs: round1(sorted.first ?? 0),
            maxMs: round1(sorted.last ?? 0),
            lastMs: round1(samples.last ?? 0)
        )
    }

    private static func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(round(p * Double(sorted.count - 1)))))
        return sorted[idx]
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }
}

/// Session-wide StarDive 6-clock summary plus per-turn records.
public struct SixClockSummary: Codable, Equatable, Sendable {
    public let endpoint: ClockStatSummary
    public let feedback: ClockStatSummary
    public let pointer: ClockStatSummary
    public let action: ClockStatSummary
    public let answer: ClockStatSummary
    public let done: ClockStatSummary
    public let totalTurns: Int
    public let totalFramesToModel: Int
    public let totalToolCalls: Int
    public let turns: [TurnClockMetrics]

    enum CodingKeys: String, CodingKey {
        case endpoint
        case feedback
        case pointer
        case action
        case answer
        case done
        case totalTurns = "total_turns"
        case totalFramesToModel = "total_frames_to_model"
        case totalToolCalls = "total_tool_calls"
        case turns
    }

    public static func compute(from turns: [TurnClockMetrics]) -> SixClockSummary {
        SixClockSummary(
            endpoint: ClockStatSummary.compute(from: turns.compactMap(\.endpointMs)),
            feedback: ClockStatSummary.compute(from: turns.compactMap(\.feedbackMs)),
            pointer: ClockStatSummary.compute(from: turns.compactMap(\.pointerMs)),
            action: ClockStatSummary.compute(from: turns.compactMap(\.actionMs)),
            answer: ClockStatSummary.compute(from: turns.compactMap(\.answerMs)),
            done: ClockStatSummary.compute(from: turns.compactMap(\.doneMs)),
            totalTurns: turns.count,
            totalFramesToModel: turns.reduce(0) { $0 + $1.framesToModel },
            totalToolCalls: turns.reduce(0) { $0 + $1.toolCallsCount },
            turns: turns
        )
    }
}

/// Per-session JSONL telemetry logger aligned with `src/copilot_skydive/telemetry.py`,
/// extended with StarDive 6-clock latency tracking and `video_offset_sec` sync for `report.html`.
///
/// Appends one JSON object per line to:
/// - `~/Library/Logs/copilot-skydive/<YYYYMMDD-HHMMSS>-swift-<sid>.jsonl` (default)
/// - `<sessionDir>/events.jsonl` when bound to a `SessionRecorder` session directory
///
/// Env controls:
/// - `SKYDIVE_TELEMETRY=0` disables default logging.
/// - `SKYDIVE_TELEMETRY_DIR` overrides the default telemetry folder.
/// - `SKYDIVE_TELEMETRY_TEXT=0` omits free-text fields (`text`, `transcript`, `reply`, `target`, etc.).
public final class TelemetryLogger: @unchecked Sendable {
    public static let shared = TelemetryLogger(config: .shared)

    private static let textFields: Set<String> = [
        "text", "transcript", "reply", "target", "instruction", "summary", "message", "prompt"
    ]

    public static let desktopActionTools: Set<String> = [
        "click", "type_text", "press_keys", "scroll", "drag", "open_app", "open_url", "menu_action", "manage_windows"
    ]

    private struct ActiveTurnState {
        var metrics: TurnClockMetrics
        let turnAnchor: CFAbsoluteTime
        var clockOrigin: CFAbsoluteTime
        var isFinished: Bool = false
    }

    public let enabled: Bool
    public let keepText: Bool
    public let sid: String
    public let fileURL: URL?

    private let startTime: CFAbsoluteTime
    private let lock = NSLock()
    private var videoAnchorTime: CFAbsoluteTime
    private var sessionEventsURL: URL?
    private var turnCounter: Int = 0
    private var activeTurn: ActiveTurnState?
    private var completedTurns: [TurnClockMetrics] = []
    private var speechStartedAt: CFAbsoluteTime?
    private var sessionFramesToModel: Int = 0
    private var sessionToolCallsCount: Int = 0

    public init(
        config: EnvConfig = .shared,
        directory: URL? = nil,
        enabledOverride: Bool? = nil,
        keepTextOverride: Bool? = nil,
        eventsFileURL: URL? = nil,
        videoAnchorTime: CFAbsoluteTime? = nil
    ) {
        self.enabled = enabledOverride ?? config.telemetryEnabled
        self.keepText = keepTextOverride ?? config.telemetryKeepText
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        self.sid = String(hex.prefix(10))
        let now = CFAbsoluteTimeGetCurrent()
        self.startTime = now
        self.videoAnchorTime = videoAnchorTime ?? now

        if let eventsFileURL {
            try? FileManager.default.createDirectory(
                at: eventsFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            self.fileURL = self.enabled ? eventsFileURL : nil
            self.sessionEventsURL = self.enabled ? eventsFileURL : nil
        } else if self.enabled {
            let dir: URL
            if let directory {
                dir = directory
            } else if let custom = config.telemetryDir, !custom.isEmpty {
                dir = URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
            } else {
                let home = FileManager.default.homeDirectoryForCurrentUser
                dir = home.appendingPathComponent("Library/Logs/copilot-skydive", isDirectory: true)
            }
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let df = DateFormatter()
            df.locale = Locale(identifier: "en_US_POSIX")
            df.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = df.string(from: Date())
            self.fileURL = dir.appendingPathComponent("\(stamp)-swift-\(sid).jsonl")
        } else {
            self.fileURL = nil
        }
    }

    public var currentTurn: Int {
        lock.lock()
        defer { lock.unlock() }
        return turnCounter
    }

    public var boundSessionEventsURL: URL? {
        lock.lock()
        defer { lock.unlock() }
        return sessionEventsURL
    }

    /// Binds this logger to a unified session directory's `events.jsonl` and synchronizes
    /// `video_offset_sec` to the recording start anchor.
    public func bindSessionOutput(
        eventsURL: URL,
        anchorTime: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        resetSessionMetrics: Bool = true
    ) {
        try? FileManager.default.createDirectory(
            at: eventsURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        lock.lock()
        sessionEventsURL = eventsURL
        videoAnchorTime = anchorTime
        if resetSessionMetrics {
            turnCounter = 0
            activeTurn = nil
            completedTurns.removeAll()
            speechStartedAt = nil
            sessionFramesToModel = 0
            sessionToolCallsCount = 0
        }
        lock.unlock()
    }

    public func unbindSessionOutput() {
        lock.lock()
        sessionEventsURL = nil
        lock.unlock()
    }

    /// Updates the monotonic recording start anchor used to compute `video_offset_sec`.
    public func setVideoAnchor(_ anchorTime: CFAbsoluteTime) {
        lock.lock()
        videoAnchorTime = anchorTime
        lock.unlock()
    }

    public func currentVideoOffsetSec(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Double {
        lock.lock()
        let anchor = videoAnchorTime
        lock.unlock()
        return Self.round3(max(0.0, timestamp - anchor))
    }

    // MARK: - 6-Clock StarDive Tracking

    public func markSpeechStarted(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        lock.lock()
        speechStartedAt = timestamp
        lock.unlock()
    }

    /// Consumes the previously recorded speech start timestamp and returns elapsed speech duration in ms.
    public func consumeSpeechDurationMs(at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard let started = speechStartedAt else { return nil }
        speechStartedAt = nil
        return Self.round1(max(0.0, (timestamp - started) * 1000.0))
    }

    /// Records a 6-clock milestone on the active turn.
    /// - `endpoint` sets the baseline clock origin for `feedback` / `pointer` / `action` / `answer` / `done`.
    /// - First-write-wins for `endpoint`, `feedback`, `pointer`, `action`, `answer`; latest-write for `done`.
    /// - Returns the recorded latency in milliseconds (or nil if no active turn / already recorded).
    @discardableResult
    public func markClock(
        _ clock: LatencyClock,
        at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent(),
        explicitMs: Double? = nil
    ) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        guard var active = activeTurn else { return nil }
        let offset = Self.round3(max(0.0, timestamp - videoAnchorTime))
        let recorded: Double?

        switch clock {
        case .endpoint:
            guard active.metrics.endpointMs == nil else { return nil }
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.turnAnchor) * 1000.0)))
            active.metrics.endpointMs = ms
            active.clockOrigin = timestamp
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms

        case .feedback:
            guard active.metrics.feedbackMs == nil else { return nil }
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.clockOrigin) * 1000.0)))
            active.metrics.feedbackMs = ms
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms

        case .pointer:
            guard active.metrics.pointerMs == nil else { return nil }
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.clockOrigin) * 1000.0)))
            active.metrics.pointerMs = ms
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms

        case .action:
            guard active.metrics.actionMs == nil else { return nil }
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.clockOrigin) * 1000.0)))
            active.metrics.actionMs = ms
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms

        case .answer:
            guard active.metrics.answerMs == nil else { return nil }
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.clockOrigin) * 1000.0)))
            active.metrics.answerMs = ms
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms

        case .done:
            let ms = Self.round1(max(0.0, explicitMs ?? ((timestamp - active.clockOrigin) * 1000.0)))
            active.metrics.doneMs = ms
            active.metrics.clockVideoOffsets[clock.rawValue] = offset
            recorded = ms
        }

        activeTurn = active
        return recorded
    }

    public func recordFrameToModel(count: Int = 1) {
        guard count > 0 else { return }
        lock.lock()
        sessionFramesToModel += count
        if var active = activeTurn {
            active.metrics.framesToModel += count
            activeTurn = active
        }
        lock.unlock()
    }

    public func recordToolCallCount(count: Int = 1) {
        guard count > 0 else { return }
        lock.lock()
        sessionToolCallsCount += count
        if var active = activeTurn {
            active.metrics.toolCallsCount += count
            activeTurn = active
        }
        lock.unlock()
    }

    /// Finalizes the active turn, marks the `done` clock, archives the turn's 6-clock metrics,
    /// and appends a `turn.end` event to JSONL.
    @discardableResult
    public func finishTurn(
        status: String = "completed",
        interrupted: Bool = false,
        error: String? = nil,
        at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> TurnClockMetrics? {
        lock.lock()
        guard var active = activeTurn, !active.isFinished else {
            lock.unlock()
            return nil
        }
        let doneMs = Self.round1(max(0.0, (timestamp - active.clockOrigin) * 1000.0))
        let doneOffset = Self.round3(max(0.0, timestamp - videoAnchorTime))
        active.metrics.doneMs = doneMs
        active.metrics.clockVideoOffsets[LatencyClock.done.rawValue] = doneOffset
        active.metrics.status = status
        active.metrics.interrupted = interrupted
        if let error, !error.isEmpty {
            active.metrics.error = String(error.prefix(400))
        }
        active.isFinished = true
        let finalized = active.metrics
        completedTurns.append(finalized)
        activeTurn = active
        lock.unlock()

        var fields: [String: Any] = [
            "source": finalized.source,
            "status": status,
            "interrupted": interrupted,
            "frames_to_model": finalized.framesToModel,
            "tool_calls_count": finalized.toolCallsCount,
            "clocks_ms": finalized.clocksDictionary(),
            "clock_video_offsets": finalized.clockVideoOffsets
        ]
        if let v = finalized.endpointMs { fields["endpoint_ms"] = v }
        if let v = finalized.feedbackMs { fields["feedback_ms"] = v }
        if let v = finalized.pointerMs { fields["pointer_ms"] = v }
        if let v = finalized.actionMs { fields["action_ms"] = v }
        if let v = finalized.answerMs { fields["answer_ms"] = v }
        if let v = finalized.doneMs { fields["done_ms"] = v }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(400)) }

        logEvent("turn.end", fields: fields, explicitTurn: finalized.turn, timestamp: timestamp)
        return finalized
    }

    public func currentTurnMetricsSnapshot() -> TurnClockMetrics? {
        lock.lock()
        defer { lock.unlock() }
        return activeTurn?.metrics
    }

    public func allTurnMetricsSnapshot() -> [TurnClockMetrics] {
        lock.lock()
        defer { lock.unlock() }
        var list = completedTurns
        if let active = activeTurn, !active.isFinished {
            list.append(active.metrics)
        }
        return list
    }

    public func sixClockSummary() -> SixClockSummary {
        let turns = allTurnMetricsSnapshot()
        let base = SixClockSummary.compute(from: turns)
        lock.lock()
        let totalFrames = max(base.totalFramesToModel, sessionFramesToModel)
        let totalTools = max(base.totalToolCalls, sessionToolCallsCount)
        lock.unlock()
        return SixClockSummary(
            endpoint: base.endpoint,
            feedback: base.feedback,
            pointer: base.pointer,
            action: base.action,
            answer: base.answer,
            done: base.done,
            totalTurns: base.totalTurns,
            totalFramesToModel: totalFrames,
            totalToolCalls: totalTools,
            turns: base.turns
        )
    }

    // MARK: - Structured Blackbox Events

    public func logSessionStart(backend: String, grounder: String?) {
        var fields: [String: Any] = [
            "kind": "swift",
            "pid": Int(getpid()),
            "bundle_id": Bundle.main.bundleIdentifier ?? "com.copilot.skydive",
            "backend": backend
        ]
        if let grounder, !grounder.isEmpty {
            fields["grounder"] = grounder
        }
        logEvent("session.start", fields: fields)
    }

    @discardableResult
    public func newTurn(
        source: String,
        prompt: String? = nil,
        frontmostApp: String? = nil,
        at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) -> Int {
        lock.lock()
        if let prev = activeTurn, !prev.isFinished {
            var archived = prev.metrics
            archived.status = "superseded"
            completedTurns.append(archived)
        }
        turnCounter += 1
        let turn = turnCounter
        let offset = Self.round3(max(0.0, timestamp - videoAnchorTime))
        let storedPrompt: String? = (keepText && prompt != nil && !prompt!.isEmpty) ? String(prompt!.prefix(500)) : nil
        let metrics = TurnClockMetrics(
            turn: turn,
            source: source,
            prompt: storedPrompt,
            frontmostApp: frontmostApp,
            startedAtVideoOffsetSec: offset
        )
        activeTurn = ActiveTurnState(metrics: metrics, turnAnchor: timestamp, clockOrigin: timestamp)
        lock.unlock()

        var fields: [String: Any] = ["source": source]
        if let prompt, !prompt.isEmpty {
            fields["prompt"] = prompt
        }
        if let frontmostApp, !frontmostApp.isEmpty {
            fields["frontmost_app"] = frontmostApp
        }
        logEvent("turn.start", fields: fields, explicitTurn: turn, timestamp: timestamp)
        return turn
    }

    public func logUserInput(source: String, text: String, isFinal: Bool = true, speechMs: Double? = nil) {
        lock.lock()
        if isFinal, var active = activeTurn, keepText, !text.isEmpty, active.metrics.prompt == nil {
            active.metrics.prompt = String(text.prefix(500))
            activeTurn = active
        }
        lock.unlock()

        var fields: [String: Any] = [
            "source": source,
            "transcript": text,
            "is_final": isFinal
        ]
        if let speechMs {
            fields["speech_ms"] = Self.round1(speechMs)
        }
        logEvent("user.input", fields: fields)
    }

    public func logWSEvent(direction: String, eventType: String, fields: [String: Any] = [:]) {
        var merged = fields
        merged["direction"] = direction
        merged["event_type"] = eventType
        let name = direction == "send" ? "ws.send" : "ws.recv"
        logEvent(name, fields: merged)
    }

    public func logPointer(
        kind: String,
        x: Double? = nil,
        y: Double? = nil,
        label: String? = nil,
        at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        let pointerMs = markClock(.pointer, at: timestamp)
        var fields: [String: Any] = [
            "kind": kind
        ]
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let label, !label.isEmpty {
            fields["target"] = label
        }
        if let pointerMs {
            fields["pointer_ms"] = pointerMs
        }
        logEvent("ui.pointer", fields: fields, timestamp: timestamp)
    }

    public func logGrounding(
        target: String,
        source: String,
        ms: Double,
        ok: Bool,
        x: Double? = nil,
        y: Double? = nil,
        escalate: Bool = false,
        error: String? = nil,
        imgX: Double? = nil,
        imgY: Double? = nil,
        candidates: [[String: Any]]? = nil,
        excludeCoords: [[String: Int]]? = nil,
        frontmostApp: String? = nil,
        dockBlocked: Bool? = nil
    ) {
        var fields: [String: Any] = [
            "target": target,
            "source": source,
            "ms": Self.round1(ms),
            "ok": ok,
            "escalate": escalate
        ]
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let imgX { fields["img_x"] = Int(round(imgX)) }
        if let imgY { fields["img_y"] = Int(round(imgY)) }
        if let candidates, !candidates.isEmpty { fields["candidates"] = candidates }
        if let excludeCoords, !excludeCoords.isEmpty { fields["exclude_coords"] = excludeCoords }
        if let frontmostApp, !frontmostApp.isEmpty { fields["frontmost_app"] = frontmostApp }
        if let dockBlocked { fields["dock_blocked"] = dockBlocked }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        logEvent("ground", fields: fields)
    }

    public func logDockIntercept(
        target: String,
        blockedCount: Int = 1,
        chosenInActiveWindow: Bool = false,
        x: Double? = nil,
        y: Double? = nil,
        reason: String? = nil,
        frontmostApp: String? = nil
    ) {
        var fields: [String: Any] = [
            "target": target,
            "blocked_count": blockedCount,
            "chosen_in_active_window": chosenInActiveWindow
        ]
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let reason, !reason.isEmpty { fields["reason"] = reason }
        if let frontmostApp, !frontmostApp.isEmpty { fields["frontmost_app"] = frontmostApp }
        logEvent("guard.dock_intercept", fields: fields)
    }

    public func logFocusCheck(
        beforeApp: String,
        afterApp: String,
        unexpectedSwitch: Bool,
        dockStrip: Bool,
        target: String? = nil,
        x: Double? = nil,
        y: Double? = nil
    ) {
        var fields: [String: Any] = [
            "before_app": beforeApp,
            "after_app": afterApp,
            "focus_verified": !unexpectedSwitch,
            "unexpected_switch": unexpectedSwitch,
            "dock_strip": dockStrip
        ]
        if let target, !target.isEmpty { fields["target"] = target }
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        logEvent("guard.focus_check", fields: fields)
    }

    public func logScreenChanged(
        step: Int,
        action: String,
        changed: Bool,
        preFrame: String? = nil,
        postFrame: String? = nil
    ) {
        var fields: [String: Any] = [
            "step": step,
            "action": action,
            "screen_changed": changed
        ]
        if let preFrame, !preFrame.isEmpty { fields["pre_frame"] = preFrame }
        if let postFrame, !postFrame.isEmpty { fields["post_frame"] = postFrame }
        logEvent("screen.changed", fields: fields)
    }

    public func logToolCall(
        name: String,
        ms: Double,
        ok: Bool,
        source: String? = nil,
        x: Double? = nil,
        y: Double? = nil,
        screenChanged: Bool? = nil,
        frontmostApp: String? = nil,
        target: String? = nil,
        error: String? = nil,
        callID: String? = nil,
        step: Int? = nil,
        args: [String: Any]? = nil,
        result: [String: Any]? = nil,
        beforeApp: String? = nil,
        preFrame: String? = nil,
        postFrame: String? = nil,
        imgX: Double? = nil,
        imgY: Double? = nil,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil
    ) {
        recordToolCallCount(count: 1)
        if Self.desktopActionTools.contains(name) {
            if name != "manage_windows" || ((args?["action"] as? String) == "focus") {
                _ = markClock(.action)
            }
        }

        var fields: [String: Any] = [
            "action": name,
            "ms": Self.round1(ms),
            "ok": ok
        ]
        if let callID, !callID.isEmpty { fields["call_id"] = callID }
        if let step { fields["step"] = step }
        if let source, !source.isEmpty { fields["source"] = source }
        if let x { fields["x"] = Int(round(x)) }
        if let y { fields["y"] = Int(round(y)) }
        if let imgX { fields["img_x"] = Int(round(imgX)) }
        if let imgY { fields["img_y"] = Int(round(imgY)) }
        if let imageWidth { fields["image_width"] = imageWidth }
        if let imageHeight { fields["image_height"] = imageHeight }
        if let screenChanged { fields["screen_changed"] = screenChanged }
        if let beforeApp, !beforeApp.isEmpty { fields["before_app"] = beforeApp }
        if let frontmostApp, !frontmostApp.isEmpty { fields["frontmost_app"] = frontmostApp }
        if let target, !target.isEmpty { fields["target"] = target }
        if let preFrame, !preFrame.isEmpty { fields["pre_frame"] = preFrame }
        if let postFrame, !postFrame.isEmpty { fields["post_frame"] = postFrame }
        if let args, !args.isEmpty { fields["args"] = sanitizeDict(args) }
        if let result, !result.isEmpty { fields["result"] = sanitizeDict(result) }
        if let error, !error.isEmpty { fields["error"] = String(error.prefix(300)) }
        logEvent("action.exec", fields: fields)
    }

    public func logAssistantFirstToken(_ preview: String? = nil, at timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()) {
        _ = markClock(.feedback, at: timestamp)
        if let answerMs = markClock(.answer, at: timestamp) {
            var fields: [String: Any] = ["answer_ms": answerMs]
            if let preview, !preview.isEmpty, keepText {
                fields["preview"] = String(preview.prefix(120))
            }
            logEvent("assistant.first_token", fields: fields, timestamp: timestamp)
        }
    }

    public func logAssistantReply(_ text: String) {
        _ = markClock(.answer)
        logEvent("assistant.reply", fields: [
            "reply": text,
            "chars": text.count
        ])
    }

    public func logError(_ message: String, context: String = "") {
        var fields: [String: Any] = ["error": String(message.prefix(400))]
        if !context.isEmpty { fields["context"] = context }
        logEvent("error", fields: fields)
    }

    public func logEvent(
        _ name: String,
        fields: [String: Any] = [:],
        explicitTurn: Int? = nil,
        timestamp: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    ) {
        lock.lock()
        let primaryURL = enabled ? fileURL : nil
        let mirrorURL = sessionEventsURL
        let turn = explicitTurn ?? turnCounter
        let elapsedMs = Self.round1((timestamp - startTime) * 1000.0)
        let videoOffset = Self.round3(max(0.0, timestamp - videoAnchorTime))
        lock.unlock()

        var destinations: [URL] = []
        if let primaryURL {
            destinations.append(primaryURL)
        }
        if let mirrorURL, mirrorURL.standardizedFileURL != primaryURL?.standardizedFileURL {
            destinations.append(mirrorURL)
        }
        guard !destinations.isEmpty else { return }

        let epochTs = Self.round3(Date().timeIntervalSince1970)
        var record: [String: Any] = [
            "ts": epochTs,
            "t_ms": elapsedMs,
            "video_offset_sec": videoOffset,
            "sid": sid,
            "turn": turn,
            "name": name
        ]

        for (k, v) in fields {
            if Self.textFields.contains(k) {
                guard keepText else { continue }
                record[k] = String(String(describing: v).prefix(500))
            } else if let sanitized = sanitizeValue(v) {
                record[k] = sanitized
            }
        }

        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else { return }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }

        lock.lock()
        defer { lock.unlock() }
        for url in destinations {
            Self.appendLine(lineData, to: url)
        }
    }

    // MARK: - Helpers

    private static func appendLine(_ lineData: Data, to url: URL) {
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: lineData)
                try? handle.close()
            }
        } else {
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? lineData.write(to: url, options: .atomic)
        }
    }

    private func sanitizeDict(_ dict: [String: Any], depth: Int = 0) -> [String: Any] {
        guard depth < 4 else { return [:] }
        var out: [String: Any] = [:]
        for (k, v) in dict {
            if Self.textFields.contains(k) {
                guard keepText else { continue }
                out[k] = String(String(describing: v).prefix(500))
            } else if let val = sanitizeValue(v, depth: depth + 1) {
                out[k] = val
            }
        }
        return out
    }

    private func sanitizeValue(_ value: Any, depth: Int = 0) -> Any? {
        if depth > 4 {
            return String(String(describing: value).prefix(200))
        }
        switch value {
        case let s as String:
            return String(s.prefix(500))
        case let num as NSNumber:
            if CFGetTypeID(num) == CFBooleanGetTypeID() {
                return num.boolValue
            }
            let d = num.doubleValue
            return d.isFinite ? num : nil
        case let dict as [String: Any]:
            return sanitizeDict(dict, depth: depth + 1)
        case let arr as [Any]:
            return arr.prefix(20).compactMap { sanitizeValue($0, depth: depth + 1) }
        case is NSNull:
            return NSNull()
        default:
            let s = String(describing: value)
            return String(s.prefix(300))
        }
    }

    private static func round1(_ v: Double) -> Double {
        (v * 10.0).rounded() / 10.0
    }

    private static func round3(_ v: Double) -> Double {
        (v * 1000.0).rounded() / 1000.0
    }
}

