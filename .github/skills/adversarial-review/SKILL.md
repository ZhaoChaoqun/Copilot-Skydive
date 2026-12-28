---
name: adversarial-review
description: Focused pre-merge adversarial code review checklist for Copilot Skydive PRs targeting concurrency races, macOS runtime physics, unidirectional overlay projection, cross-PR semantic regressions, prompt cache safety, and SwiftUI/NSPanel contracts.
---

# Adversarial Review Checklist (Copilot Skydive)

Run this checklist against the PR diff before merging. Look for silent semantic bugs that still compile cleanly under `-warnings-as-errors` and pass happy-path unit tests.

## 1. Concurrency, Epoch & Async Suspension Races

- **Epoch & cancellation re-checks**: After every `await` in `DesktopSession`, `SessionCaptureCoordinator`, `AdaptiveWaitController`, or command execution loops, verify `epoch == turnEpoch && !Task.isCancelled` before mutating shared state, posting input, or attaching frames.
- **FIFO & orphan-frame rollback**: Confirm interrupted turns cancel cleanly, drop stale pending commands, and roll back uncommitted/orphan user turns so the server `previous_response_id` chain stays consistent.
- **Off-main input & thread safety**: Verify no `CGEvent` / `VirtualInput` calls run on `@MainActor` (must use `VirtualInput.performOffMain`), and check `@unchecked Sendable` types for complete lock coverage without holding locks across `await`.

## 2. macOS Localization, ScreenCaptureKit Physics & Input Safety

- **Localization traps**: Never rely solely on English WindowServer owner names (`"Spotlight"` is `"聚焦"` on `zh_CN`). Check bundle ID PID matching (`com.apple.Spotlight`) with localized fallback and fail-closed geometry/alpha/layer bounds.
- **SCStream 15 fps & `.idle` physics**: Verify capture/watchdog code accounts for ~15 fps (`66.7ms` nominal, `83.3ms` 5-vsync jitter), monotonically tracked `sequence` numbers, and `.idle` callbacks where `imageBuffer == nil` (must refresh liveness rather than expiring static screens during LLM TTFT).
- **Locked screen, Secure Input & emergency stop**: Check that `SecureInputFocus`, `ExternalAppTracker`, and `PhysicalInputMonitor` (`DoubleEscapeDetector`) remain intact and never deadlock or swallow user escape inputs.

## 3. Unidirectional Overlay Projection & Multi-Display Resurrection

- **Single source of truth**: Every UI dismissal/drag hook (`onFloatingLabelDismissed`, `onShapeGroupDismissed`, `onGlassPlatterDismissed`, `onGlassPlatterMoved`) must remove/update entries in `DesktopDrawingOverlay` or `InkLayer` and re-project via `DesktopOverlayProjector`. Look for any path that mutates `AppState` without mutating canonical storage.
- **Atomic display-switch ordering**: Verify `finalizeCapturedFrame` runs `setLatestFrame(backdropImage:)` → `updateCoordinateSpace(from:)` → `setActiveDisplay` / `syncDrawingOverlayToAppState()` → `state.activeCapturedDisplayID`.
- **Multi-display round-trip**: Trace `Display 1 -> Display 2 -> Display 1` transitions for shape/pen/label/platter resurrection, cross-display ID collision (same ID on two displays), `ptScale != 1.0` double-scaling, and stale `lastMultiDisplayLayout` on nil capture.

## 4. Cross-PR Silent Semantic Interactions

- **`CapturedFrame` fields**: Verify multi-display composition and fallback JPEG re-encoding preserve uncomposed `backdropCGImage` so contrast sampling (`BackdropContrastResolver`) never samples the appended thumbnail strip.
- **Protocol default extensions**: When adding methods to `RealtimeTransport` or other protocols with default no-op extensions, verify every concrete actor (`ResponsesClient`, `ResponsesVoiceDirectTransport`) actually witnesses the requirement rather than silently falling back to a default no-op.
- **Config defaults & clamping**: Check `EnvConfig` defaults (`SKYDIVE_OVERLAY_CAPTURABLE=1`, `SKYDIVE_POINTER_MARKER=0`, `SKYDIVE_VAD_MIN_UTTERANCE_PEAK_RMS=0.015`, `SKYDIVE_SMART_TURN_TENTATIVE_COMMIT_MS=800`) and confirm tests, docs, and `.env.example` agree.

## 5. Prompt Cache Safety & App-Agnostic Prompt Invariants

- **KV Prompt Cache stability**: Verify routine single-display continuations and strip toggles do NOT call `setInstructions`, change `SKYDIVE_CAPTURE_MAX_WIDTH`, or rewrite the committed `syncedItemCount` prefix (only explicit reset or watermark compaction may alter history).
- **Prompt invariants**: Check `SkydiveSystemPrompt.swift` for zero hardcoded app/game names, zero magic batch step-count quotas (`1–4`, `6–10`), zero TTS instructions, and full `ReplyStreamParser` round-trip validity for every command in `## Examples`.

## 6. SwiftUI `@Published` Fanout & `NSPanel` Contracts

- **Zero unnecessary `objectWillChange` fanout**: Reject any new `>5 Hz` or zero-UI-reader `@Published` property on top-level `AppState` (high-frequency state belongs in leaf models like `AudioMeterModel`).
- **`NSPanel` click-through & focus safety**: Verify all non-input overlay panels preserve `ignoresMouseEvents == true`, `.nonactivatingPanel`, `canBecomeKey == false`, `canBecomeMain == false`, and `applyOverlaySharingType(to:)`, and that interactive panels never steal key/main focus or drift in frame geometry on state transitions.
