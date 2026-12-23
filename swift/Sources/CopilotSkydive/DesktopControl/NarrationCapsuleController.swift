import CoreGraphics
import Foundation

/// Dual-mode exit choreography for the bottom narration capsule (`AppState.streamingAnswer`).
public enum NarrationExitKind: String, Equatable, Sendable {
    /// Soft blur + opacity fade + slight shrink over `220ms` when dwell expires naturally.
    case naturalTimeout
    /// Crisp `67ms` left-to-right clip-mask wipe sweep reusing `LeftToRightWipeMask` on active interruption.
    case activeInterrupt
}

/// Active interruption events that trigger `.activeInterrupt` immediately.
public enum NarrationInterruptReason: String, Equatable, Sendable {
    case newVoiceTurn
    case newTask
    case escapeInterrupt
    case clearCommand
    case manualClose
}

/// Pure, unit-testable snapshot of the narration capsule exit transform at a given elapsed time.
public struct NarrationExitSnapshot: Equatable, Sendable {
    public let kind: NarrationExitKind
    public let progress: Double
    public let opacity: Double
    public let blurRadius: CGFloat
    public let scale: CGFloat
    public let wipeProgress: CGFloat
    public let isComplete: Bool

    public init(
        kind: NarrationExitKind,
        progress: Double,
        opacity: Double,
        blurRadius: CGFloat,
        scale: CGFloat,
        wipeProgress: CGFloat,
        isComplete: Bool
    ) {
        self.kind = kind
        self.progress = progress
        self.opacity = opacity
        self.blurRadius = blurRadius
        self.scale = scale
        self.wipeProgress = wipeProgress
        self.isComplete = isComplete
    }
}

/// Deterministic context-aware auto-dismiss timing and dual-exit animation policy
/// for the Bottom Narration Capsule (`state.streamingAnswer`).
public struct NarrationAutoDismissPolicy: Equatable, Sendable {
    /// Shared `ink text1` timing curve so detached-dot completion and 67ms wipe sweep stay 100% consistent.
    public var inkTiming: InkTextPillTiming
    /// Extra grace after `ink text1` post-stream detached-dot cycle (`~1.40s`) when a formal visual answer is present (`total ~2.20s`).
    public var visualAnswerGraceDuration: Double
    /// Base adaptive reading dwell for action-only turns (`hasFormalVisualAnswer == false`).
    public var actionOnlyBaseDwell: Double
    /// Per-character adaptive reading increment for action-only turns.
    public var actionOnlyPerCharDwell: Double
    /// Minimum adaptive reading dwell (`2.5s`).
    public var actionOnlyMinDwell: Double
    /// Maximum adaptive reading dwell (`4.5s`).
    public var actionOnlyMaxDwell: Double
    /// Hard cap while a multi-step turn continues running without new narration (`4.5s`).
    public var midTaskHardCap: Double
    /// Grace window after pointer leaves a hovered narration capsule before natural timeout exit (`0.8s`).
    public var hoverResumeGraceDuration: Double
    /// Natural timeout fade + blur + slight shrink exit duration (`220ms`).
    public var naturalTimeoutExitDuration: Double
    /// Peak Gaussian blur radius during `.naturalTimeout` exit (`4pt`).
    public var naturalTimeoutMaxBlur: CGFloat
    /// Terminal scale during `.naturalTimeout` exit (`0.96`).
    public var naturalTimeoutEndScale: CGFloat

    public static let `default` = NarrationAutoDismissPolicy()

    public init(
        inkTiming: InkTextPillTiming = .default,
        visualAnswerGraceDuration: Double = 0.80,
        actionOnlyBaseDwell: Double = 2.50,
        actionOnlyPerCharDwell: Double = 0.04,
        actionOnlyMinDwell: Double = 2.50,
        actionOnlyMaxDwell: Double = 4.50,
        midTaskHardCap: Double = 4.50,
        hoverResumeGraceDuration: Double = 0.80,
        naturalTimeoutExitDuration: Double = 0.220,
        naturalTimeoutMaxBlur: CGFloat = 4.0,
        naturalTimeoutEndScale: CGFloat = 0.96
    ) {
        self.inkTiming = inkTiming
        self.visualAnswerGraceDuration = max(0.0, visualAnswerGraceDuration)
        self.actionOnlyBaseDwell = max(0.0, actionOnlyBaseDwell)
        self.actionOnlyPerCharDwell = max(0.0, actionOnlyPerCharDwell)
        self.actionOnlyMinDwell = max(0.0, actionOnlyMinDwell)
        self.actionOnlyMaxDwell = max(self.actionOnlyMinDwell, actionOnlyMaxDwell)
        self.midTaskHardCap = max(0.1, midTaskHardCap)
        self.hoverResumeGraceDuration = max(0.0, hoverResumeGraceDuration)
        self.naturalTimeoutExitDuration = max(0.01, naturalTimeoutExitDuration)
        self.naturalTimeoutMaxBlur = max(0.0, naturalTimeoutMaxBlur)
        self.naturalTimeoutEndScale = min(1.0, max(0.5, naturalTimeoutEndScale))
    }

    /// Post-stream detached-dot choreography duration (`metaballDetach + detachedDotHold + detachedDotFade`, default `1.40s`).
    public var postStreamDotCycleDuration: Double {
        inkTiming.metaballDetachDuration
            + inkTiming.detachedDotHoldDuration
            + inkTiming.detachedDotFadeDuration
    }

    /// Total post-stream dwell when the turn also emitted a formal visual answer (`~1.40s + 0.80s = ~2.20s`).
    public var visualAnswerTotalDwell: Double {
        postStreamDotCycleDuration + visualAnswerGraceDuration
    }

    /// Crisp left-to-right wipe sweep duration on active interruption (`67ms`).
    public var activeInterruptExitDuration: Double {
        inkTiming.wipeExitDuration
    }

    /// Adaptive reading dwell for an action-only turn with `stop`: `clamp(2.5 + charCount * 0.04, 2.5, 4.5)`.
    public func actionOnlyDwell(characterCount: Int) -> Double {
        let count = max(0, characterCount)
        let raw = actionOnlyBaseDwell + Double(count) * actionOnlyPerCharDwell
        return min(actionOnlyMaxDwell, max(actionOnlyMinDwell, raw))
    }

    /// Computes post-stream dwell duration before `.naturalTimeout` exit fires.
    public func dwellDuration(
        characterCount: Int,
        hasFormalVisualAnswer: Bool,
        isTurnContinuing: Bool
    ) -> Double {
        if hasFormalVisualAnswer {
            return min(midTaskHardCap, visualAnswerTotalDwell)
        }
        if isTurnContinuing {
            return midTaskHardCap
        }
        return actionOnlyDwell(characterCount: characterCount)
    }

    public func exitDuration(for kind: NarrationExitKind) -> Double {
        switch kind {
        case .naturalTimeout:
            return naturalTimeoutExitDuration
        case .activeInterrupt:
            return activeInterruptExitDuration
        }
    }

    /// Evaluates visual parameters for either exit animation at `elapsed` seconds since exit start.
    public func evaluateExit(kind: NarrationExitKind, elapsed rawElapsed: Double) -> NarrationExitSnapshot {
        let elapsed = max(0.0, rawElapsed)
        switch kind {
        case .naturalTimeout:
            let duration = naturalTimeoutExitDuration
            let p = min(1.0, elapsed / duration)
            // Ease-out quadratic for soft, unhurried dissolution
            let eased = 1.0 - (1.0 - p) * (1.0 - p)
            let opacity = max(0.0, 1.0 - eased)
            let blur = naturalTimeoutMaxBlur * CGFloat(eased)
            let scale = 1.0 - (1.0 - naturalTimeoutEndScale) * CGFloat(eased)
            return NarrationExitSnapshot(
                kind: .naturalTimeout,
                progress: p,
                opacity: opacity,
                blurRadius: blur,
                scale: scale,
                wipeProgress: 0.0,
                isComplete: elapsed >= duration - 1e-9
            )

        case .activeInterrupt:
            let duration = activeInterruptExitDuration
            let p = min(1.0, elapsed / duration)
            let wipe = inkTiming.evaluateWipeExit(elapsed: elapsed)
            return NarrationExitSnapshot(
                kind: .activeInterrupt,
                progress: p,
                opacity: 1.0,
                blurRadius: 0.0,
                scale: 1.0,
                wipeProgress: wipe,
                isComplete: elapsed >= duration - 1e-9
            )
        }
    }
}

/// Lifecycle phase of the bottom narration capsule.
public enum NarrationCapsulePhase: Equatable, Sendable {
    case hidden
    case streaming(text: String)
    case dwelling(text: String, deadline: TimeInterval)
    case hoverPaused(text: String)
    case exiting(text: String, kind: NarrationExitKind, startedAt: TimeInterval)
}

/// Pure, deterministic state machine governing narration display, in-place replacement,
/// hover pause/resume, context-aware auto-dismiss dwell, and dual exit animations.
public struct NarrationCapsuleStateMachine: Equatable, Sendable {
    public let policy: NarrationAutoDismissPolicy
    public private(set) var phase: NarrationCapsulePhase = .hidden
    public private(set) var isHovering: Bool = false
    public private(set) var hasFormalVisualAnswer: Bool = false
    public private(set) var isTurnContinuing: Bool = false
    public private(set) var streamCompletedAt: TimeInterval? = nil
    /// Incremented only when entering from `.hidden` or `.exiting` so in-place replacements keep view identity.
    public private(set) var generation: UInt64 = 0
    public private(set) var lastInterruptReason: NarrationInterruptReason? = nil

    public init(policy: NarrationAutoDismissPolicy = .default) {
        self.policy = policy
    }

    public var visibleText: String? {
        switch phase {
        case .hidden:
            return nil
        case .streaming(let text),
             .dwelling(let text, _),
             .hoverPaused(let text),
             .exiting(let text, _, _):
            return text
        }
    }

    public var isVisible: Bool {
        if case .hidden = phase { return false }
        return true
    }

    public var activeExit: (kind: NarrationExitKind, startedAt: TimeInterval)? {
        if case .exiting(_, let kind, let startedAt) = phase {
            return (kind: kind, startedAt: startedAt)
        }
        return nil
    }

    /// Next timestamp at which `advance(to:)` should be called to trigger a state transition, if any.
    public var nextScheduledDeadline: TimeInterval? {
        switch phase {
        case .hidden, .streaming, .hoverPaused:
            return nil
        case .dwelling(_, let deadline):
            return deadline
        case .exiting(_, let kind, let startedAt):
            return startedAt + policy.exitDuration(for: kind)
        }
    }

    /// Receives new or updated narration text from `AppState.streamingAnswer`.
    /// Replaces text in-place and resets the auto-dismiss timer cleanly without stacking.
    public mutating func receiveNarration(
        _ rawText: String,
        isStreaming: Bool,
        hasFormalVisualAnswer: Bool,
        isTurnContinuing: Bool,
        now: TimeInterval
    ) {
        let text = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        self.hasFormalVisualAnswer = hasFormalVisualAnswer
        self.isTurnContinuing = isTurnContinuing
        self.lastInterruptReason = nil

        switch phase {
        case .hidden, .exiting:
            generation &+= 1
        case .streaming, .dwelling, .hoverPaused:
            // In-place replacement: keep same capsule identity, reset countdown cleanly.
            break
        }

        if isStreaming {
            streamCompletedAt = nil
            phase = .streaming(text: text)
        } else {
            streamCompletedAt = now
            if isHovering {
                phase = .hoverPaused(text: text)
            } else {
                let dwell = policy.dwellDuration(
                    characterCount: text.count,
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing
                )
                phase = .dwelling(text: text, deadline: now + dwell)
            }
        }
    }

    /// Marks the active narration stream as finished and arms the context-aware auto-dismiss deadline.
    public mutating func completeStream(
        hasFormalVisualAnswer: Bool,
        isTurnContinuing: Bool,
        now: TimeInterval
    ) {
        self.hasFormalVisualAnswer = hasFormalVisualAnswer
        self.isTurnContinuing = isTurnContinuing

        switch phase {
        case .streaming(let text):
            streamCompletedAt = now
            if isHovering {
                phase = .hoverPaused(text: text)
            } else {
                let dwell = policy.dwellDuration(
                    characterCount: text.count,
                    hasFormalVisualAnswer: hasFormalVisualAnswer,
                    isTurnContinuing: isTurnContinuing
                )
                phase = .dwelling(text: text, deadline: now + dwell)
            }

        case .dwelling(let text, _):
            recomputeDwellingDeadline(text: text, now: now)

        case .hidden, .hoverPaused, .exiting:
            break
        }
    }

    /// Updates turn context (e.g., a formal visual answer appeared or the turn finished with `stop`)
    /// and re-evaluates any active post-stream dwell deadline.
    public mutating func updateTurnContext(
        hasFormalVisualAnswer: Bool,
        isTurnContinuing: Bool,
        now: TimeInterval
    ) {
        let changed = (self.hasFormalVisualAnswer != hasFormalVisualAnswer)
            || (self.isTurnContinuing != isTurnContinuing)
        self.hasFormalVisualAnswer = hasFormalVisualAnswer
        self.isTurnContinuing = isTurnContinuing

        guard changed else { return }
        if case .dwelling(let text, _) = phase {
            recomputeDwellingDeadline(text: text, now: now)
        }
    }

    /// Pauses auto-dismiss while pointer hovers the capsule; leaving resumes with `0.8s` grace before natural timeout exit.
    public mutating func setHovering(_ hovering: Bool, now: TimeInterval) {
        isHovering = hovering
        if hovering {
            if case .dwelling(let text, _) = phase {
                phase = .hoverPaused(text: text)
            }
        } else {
            if case .hoverPaused(let text) = phase {
                phase = .dwelling(text: text, deadline: now + policy.hoverResumeGraceDuration)
            }
        }
    }

    /// Immediately transitions any visible capsule into `.activeInterrupt` (67ms left-to-right wipe sweep).
    public mutating func triggerActiveInterrupt(
        _ reason: NarrationInterruptReason,
        now: TimeInterval
    ) {
        lastInterruptReason = reason
        switch phase {
        case .hidden:
            isHovering = false
            streamCompletedAt = nil

        case .streaming(let text),
             .dwelling(let text, _),
             .hoverPaused(let text):
            isHovering = false
            streamCompletedAt = nil
            phase = .exiting(text: text, kind: .activeInterrupt, startedAt: now)

        case .exiting(let text, .naturalTimeout, _):
            isHovering = false
            streamCompletedAt = nil
            phase = .exiting(text: text, kind: .activeInterrupt, startedAt: now)

        case .exiting(_, .activeInterrupt, _):
            break
        }
    }

    /// Advances time-driven transitions (`.dwelling` -> `.exiting(.naturalTimeout)` and `.exiting` -> `.hidden`).
    public mutating func advance(to now: TimeInterval) {
        switch phase {
        case .dwelling(let text, let deadline):
            if now >= deadline - 1e-9 {
                phase = .exiting(text: text, kind: .naturalTimeout, startedAt: now)
            }

        case .exiting(_, let kind, let startedAt):
            let duration = policy.exitDuration(for: kind)
            if now - startedAt >= duration - 1e-9 {
                isHovering = false
                streamCompletedAt = nil
                phase = .hidden
            }

        case .hidden, .streaming, .hoverPaused:
            break
        }
    }

    private mutating func recomputeDwellingDeadline(text: String, now: TimeInterval) {
        let origin = streamCompletedAt ?? now
        let dwell = policy.dwellDuration(
            characterCount: text.count,
            hasFormalVisualAnswer: hasFormalVisualAnswer,
            isTurnContinuing: isTurnContinuing
        )
        let newDeadline = origin + dwell
        if now >= newDeadline {
            phase = .exiting(text: text, kind: .naturalTimeout, startedAt: now)
        } else {
            phase = .dwelling(text: text, deadline: newDeadline)
        }
    }
}
