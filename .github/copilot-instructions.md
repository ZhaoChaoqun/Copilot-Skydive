# Copilot Skydive — Repository Engineering Rules

These invariants encode hard-won architectural, macOS runtime, and performance rules established across Copilot Skydive. Treat them as mandatory contracts for all changes in this repository.

## 1. Product Invariants

- **Pure native Swift (macOS 15+)**: `swift/Package.swift` has **zero external Swift dependencies**. Do not add third-party Swift packages, Electron/web wrappers, or scripting runtimes to the product.
- **Zero TTS**: Copilot Skydive is a silent visual Liquid Glass copilot (auto-fading bottom narration capsule, desktop `ink text1` pills, vector shapes, platters, and floating canvases). Never add speech synthesis or TTS audio output.
- **100% app-agnostic prompts**: `SkydiveSystemPrompt.swift` must never hardcode app or game names (e.g. Teams, 2048, Slack, Chrome, Safari, WeChat, Discord) or magic batch step-count quotas (`1–4`, `6–10`). Keep batching rules principle-based (throughput on predictable actions + boundary yield on unseen UI / modals / irreversible transitions).

## 2. macOS Runtime Physics

- **ScreenCaptureKit (`SCStream`) 15 fps & `.idle` frames**: `SCStream` is damage-driven at ~15 fps (`66.7ms` nominal, `83.3ms` 5-vsync jitter on 60 Hz displays) and delivers `.idle` sample buffers with `imageBuffer == nil` while the screen is static.
  - Stabilization and watchdog loops must respect frame `sequence` progression rather than treating duplicate thumbnails as fresh post-action samples.
  - Static streams must refresh liveness across `.idle` callbacks (`StreamThumbnailBuffer.recordIdleHeartbeat`) so multi-second LLM TTFT never falsely expires a healthy stream.
- **Localized macOS window owner names & macOS 27.3 Spotlight (`com.apple.campo`)**: WindowServer owner names are localized (e.g. Spotlight is `"聚焦"` on `zh_CN`), and macOS 27.3 hosts the Spotlight search bar inside `/System/Applications/Siri AI.app` (`com.apple.campo`, owner `"Siri"`). Always identify system overlays by bundle ID PID (`com.apple.Spotlight` and `com.apple.campo`, with localized owner fallback) combined with fail-closed bounds/alpha/layer/centering checks and pre-hotkey snapshot guards.
- **Off-main input injection**: Never construct or post `CGEvent` / `VirtualInput` events on `@MainActor`. Dispatch input synthesis through `VirtualInput.performOffMain`.
- **Secure Input & user interrupt**: Preserve `SecureInputFocus`, `ExternalAppTracker`, and `PhysicalInputMonitor` (`DoubleEscapeDetector`) guards so user overrides take effect immediately.

## 3. Unidirectional Single Source of Truth

- **Canonical overlay ownership**: `DesktopDrawingOverlay` and `InkLayer` are the sole authorities for desktop annotations and ink. All UI dismissal and drag callbacks (`onFloatingLabelDismissed`, `onShapeGroupDismissed`, `onGlassPlatterDismissed`, `onGlassPlatterMoved`) must mutate canonical storage first and project unidirectionally to `AppState` through `DesktopOverlayProjector`. Never leave dismissed items in canonical storage where a later sync or display switch can resurrect them.
- **Atomic frame finalization (`SessionCaptureCoordinator.finalizeCapturedFrame`)**: Frame acceptance must obey this exact order:
  1. `setLatestFrame(finalFrame, backdropImage: primaryBackdrop)` (preserving the uncomposed primary display `backdropCGImage` when a multi-display thumbnail strip is composed)
  2. `updateCoordinateSpace(from: finalFrame)`
  3. `drawingOverlay.setActiveDisplay` + `inkLayer.setActiveDisplay` + `syncDrawingOverlayToAppState()` (on display change)
  4. `state.activeCapturedDisplayID = capturedDisplayID` last, so synchronous `@Published` observers never see the new display ID while shapes/labels still belong to the previous display.

## 4. UI, Transport & Performance Contracts

- **Non-input overlay `NSPanel` contract**: All non-input overlay panels (`InkOverlayPanel`, main `NarrationCapsuleFloatingPanel`, `AgentCursorPanel`) must enforce `ignoresMouseEvents == true`, `.nonactivatingPanel` style mask, `canBecomeKey == false`, `canBecomeMain == false`, and `applyOverlaySharingType(to:)`.
- **No high-frequency or zero-reader `@Published` on `AppState`**: Ban `>5 Hz` or UI-unread `@Published` properties on top-level `AppState`. Isolate high-frequency telemetry such as audio levels in dedicated leaf observables (`AudioMeterModel`), and keep non-UI metadata non-`@Published` to eliminate SwiftUI `objectWillChange` fanout.
- **Prompt cache & delta-chain preservation**: Preserve the Azure `/openai/v1/responses` `previous_response_id` delta chain and `syncedItemCount` committed prefix. Never call `setInstructions` across routine single-display / thumbnail-strip transitions, and keep `SKYDIVE_CAPTURE_MAX_WIDTH` constant per session.
- **Protocol-first transport dispatch**: `DesktopSession` and its coordinators must dispatch through `RealtimeTransport` protocol methods — never introduce concrete `as? Responses*` downcasts.

## 5. Build & Test Verification

- Validate every code change with warnings treated as errors (0 warnings, 0 failures):
  ```bash
  swift build --package-path swift -Xswiftc -warnings-as-errors
  swift test --package-path swift -Xswiftc -warnings-as-errors
  ```
- Write deterministic tests with realistic fixtures:
  - Non-1.0 `ptScale` (e.g. `2.0`, `1280×720` picture → `2560×1440` screen) to catch font/coordinate double-scaling;
  - Realistic hardware microphone noise floor (`linear_rms = 0.002`) alongside far-field (`0.008` / `0.012`) and near-field (`0.06`) speech;
  - Full `Display 1 -> Display 2 -> Display 1` multi-display round-trips verifying geometry, backdrop contrast, and zero overlay resurrection.
