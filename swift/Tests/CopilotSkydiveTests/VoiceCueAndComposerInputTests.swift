import AppKit
import Carbon
import Foundation
import SwiftUI
import XCTest
@testable import CopilotSkydive

final class VoiceCueAndComposerInputTests: XCTestCase {

    // MARK: - Helpers

    private func makeIsolatedDefaults() throws -> (defaults: UserDefaults, cleanup: () -> Void) {
        let suiteName = "skydive.voicecue.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        return (defaults, { defaults.removePersistentDomain(forName: suiteName) })
    }

    private func readUInt16LE(_ data: Data, offset: Int) -> UInt16 {
        let b0 = UInt16(data[offset])
        let b1 = UInt16(data[offset + 1]) << 8
        return b0 | b1
    }

    private func readUInt32LE(_ data: Data, offset: Int) -> UInt32 {
        let b0 = UInt32(data[offset])
        let b1 = UInt32(data[offset + 1]) << 8
        let b2 = UInt32(data[offset + 2]) << 16
        let b3 = UInt32(data[offset + 3]) << 24
        return b0 | b1 | b2 | b3
    }

    private func rms(of samples: ArraySlice<Int16>) -> Double {
        guard !samples.isEmpty else { return 0.0 }
        var sumSq = 0.0
        for s in samples {
            let norm = Double(s) / 32_768.0
            sumSq += norm * norm
        }
        return sqrt(sumSq / Double(samples.count))
    }

    private func estimatedFrequencyHz(of samples: ArraySlice<Int16>, sampleRate: Double) -> Double {
        guard samples.count > 2 else { return 0.0 }
        var crossings = 0
        var prev = samples[samples.startIndex]
        for idx in samples.index(after: samples.startIndex)..<samples.endIndex {
            let cur = samples[idx]
            if (prev <= 0 && cur > 0) || (prev >= 0 && cur < 0) {
                crossings += 1
            }
            prev = cur
        }
        let durationSeconds = Double(samples.count) / sampleRate
        return Double(crossings) / (2.0 * durationSeconds)
    }

    private func makeKeyEvent(
        keyCode: UInt16,
        characters: String,
        modifiers: NSEvent.ModifierFlags = [],
        windowNumber: Int = 0
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: windowNumber,
                context: nil,
                characters: characters,
                charactersIgnoringModifiers: characters,
                isARepeat: false,
                keyCode: keyCode
            )
        )
    }

    // MARK: - 1. VoiceCueSoundPlayer & WAV Synthesis

    func testWAVSynthesisHeaderLengthAndNSSoundDecodingForAllCues() {
        let sampleRate = VoiceCueSynthesizer.defaultSampleRate

        for cue in VoiceCueKind.allCases {
            let samples = VoiceCueSynthesizer.synthesizeSamples(for: cue, sampleRate: sampleRate)
            let expectedSampleCount = Int((cue.durationSeconds * Double(sampleRate)).rounded())
            XCTAssertEqual(samples.count, expectedSampleCount, "\(cue.rawValue) sample count mismatch")
            XCTAssertEqual(samples.first, 0, "\(cue.rawValue) must start at zero to avoid click")
            XCTAssertEqual(samples.last, 0, "\(cue.rawValue) must end at zero to avoid click")
            XCTAssertGreaterThan(rms(of: samples[...]), 0.01, "\(cue.rawValue) must contain audible energy")

            let wav = VoiceCueSynthesizer.synthesizeWAV(for: cue, sampleRate: sampleRate)
            let expectedDataBytes = expectedSampleCount * 2
            XCTAssertEqual(wav.count, VoiceCueSynthesizer.wavHeaderSize + expectedDataBytes)

            // Canonical RIFF / WAVE / fmt / data header checks
            XCTAssertEqual(String(data: wav.subdata(in: 0..<4), encoding: .ascii), "RIFF")
            XCTAssertEqual(readUInt32LE(wav, offset: 4), UInt32(36 + expectedDataBytes))
            XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
            XCTAssertEqual(String(data: wav.subdata(in: 12..<16), encoding: .ascii), "fmt ")
            XCTAssertEqual(readUInt32LE(wav, offset: 16), 16) // PCM subchunk size
            XCTAssertEqual(readUInt16LE(wav, offset: 20), 1)  // AudioFormat = PCM
            XCTAssertEqual(readUInt16LE(wav, offset: 22), 1)  // Mono
            XCTAssertEqual(readUInt32LE(wav, offset: 24), UInt32(sampleRate))
            XCTAssertEqual(readUInt32LE(wav, offset: 28), UInt32(sampleRate * 2))
            XCTAssertEqual(readUInt16LE(wav, offset: 32), 2)  // BlockAlign
            XCTAssertEqual(readUInt16LE(wav, offset: 34), 16) // BitsPerSample
            XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
            XCTAssertEqual(readUInt32LE(wav, offset: 40), UInt32(expectedDataBytes))

            // Verify AppKit's real NSSound(data:) parser accepts the in-memory WAV buffer.
            XCTAssertNotNil(NSSound(data: wav), "NSSound(data:) must decode synthesized WAV for \(cue.rawValue)")
        }
    }

    func testAcousticProfilesAreDistinctRisingDescendingAndDoublePulse() {
        let sr = Double(VoiceCueSynthesizer.defaultSampleRate)
        let startSamples = VoiceCueSynthesizer.synthesizeSamples(for: .startListening)
        let stopSamples = VoiceCueSynthesizer.synthesizeSamples(for: .stopListening)
        let interruptSamples = VoiceCueSynthesizer.synthesizeSamples(for: .interrupt)

        let startWAV = VoiceCueSynthesizer.synthesizeWAV(for: .startListening)
        let stopWAV = VoiceCueSynthesizer.synthesizeWAV(for: .stopListening)
        let interruptWAV = VoiceCueSynthesizer.synthesizeWAV(for: .interrupt)
        XCTAssertNotEqual(startWAV, stopWAV)
        XCTAssertNotEqual(startWAV, interruptWAV)
        XCTAssertNotEqual(stopWAV, interruptWAV)

        // Duration ordering: startListening (ultra-short <= 85ms) < interrupt (110ms) < stopListening (150ms)
        XCTAssertLessThanOrEqual(VoiceCueKind.startListening.durationMs, 85)
        XCTAssertEqual(VoiceCueKind.startListening.durationMs, 80)
        XCTAssertEqual(VoiceCueKind.interrupt.durationMs, 110)
        XCTAssertEqual(VoiceCueKind.stopListening.durationMs, 150)

        // Start cue rises in pitch between tone 1 (4..30ms) and tone 2 (44..74ms).
        let startFirstHz = estimatedFrequencyHz(of: startSamples[Int(0.004 * sr)..<Int(0.030 * sr)], sampleRate: sr)
        let startSecondHz = estimatedFrequencyHz(of: startSamples[Int(0.044 * sr)..<Int(0.074 * sr)], sampleRate: sr)
        XCTAssertGreaterThan(
            startSecondHz,
            startFirstHz * 1.25,
            "startListening must rise in pitch (first=\(startFirstHz)Hz, second=\(startSecondHz)Hz)"
        )

        // Stop cue descends in pitch between tone 1 (0..45ms) and tone 2 (85..140ms).
        let stopFirstHz = estimatedFrequencyHz(of: stopSamples[Int(0.005 * sr)..<Int(0.045 * sr)], sampleRate: sr)
        let stopSecondHz = estimatedFrequencyHz(of: stopSamples[Int(0.085 * sr)..<Int(0.140 * sr)], sampleRate: sr)
        XCTAssertLessThan(
            stopSecondHz,
            stopFirstHz * 0.80,
            "stopListening must descend in pitch (first=\(stopFirstHz)Hz, second=\(stopSecondHz)Hz)"
        )

        // Interrupt cue is a muted lower-frequency double-pulse with a clear quiet valley between pulses.
        let pulse1RMS = rms(of: interruptSamples[Int(0.002 * sr)..<Int(0.022 * sr)])
        let valleyRMS = rms(of: interruptSamples[Int(0.033 * sr)..<Int(0.048 * sr)])
        let pulse2RMS = rms(of: interruptSamples[Int(0.052 * sr)..<Int(0.075 * sr)])
        XCTAssertGreaterThan(pulse1RMS, valleyRMS * 3.0, "interrupt pulse 1 must stand out above inter-pulse valley")
        XCTAssertGreaterThan(pulse2RMS, valleyRMS * 3.0, "interrupt pulse 2 must stand out above inter-pulse valley")

        let interruptHz = estimatedFrequencyHz(of: interruptSamples[Int(0.002 * sr)..<Int(0.028 * sr)], sampleRate: sr)
        XCTAssertLessThan(interruptHz, startFirstHz * 0.8, "interrupt tap must sit noticeably lower than chime tones")
        XCTAssertLessThan(interruptHz, stopFirstHz * 0.7, "interrupt tap must sit noticeably lower than stop chime")
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ value: Value) {
            self.storage = value
        }

        var value: Value {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }

        func mutate(_ transform: (inout Value) -> Void) {
            lock.withLock { transform(&storage) }
        }
    }

    func testVoiceCueToggleViaEnvConfigUserDefaultsAndRuntimeSetter() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let played = LockedBox<[VoiceCueKind]>([])
        let recorder: VoiceCueSoundPlayer.PlaybackHandler = { cue, wav in
            XCTAssertGreaterThan(wav.count, VoiceCueSynthesizer.wavHeaderSize)
            played.mutate { $0.append(cue) }
            return true
        }

        // Default is enabled when neither EnvConfig nor UserDefaults sets a value.
        let defaultPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            playbackHandler: recorder
        )
        XCTAssertTrue(defaultPlayer.isEnabled)
        XCTAssertTrue(defaultPlayer.play(.startListening, at: 10.0))
        defaultPlayer.waitForPendingPlayback()
        XCTAssertEqual(played.value, [.startListening])

        // Disabling via runtime toggle stops playback and persists to UserDefaults.
        defaultPlayer.setEnabled(false)
        XCTAssertFalse(defaultPlayer.isEnabled)
        XCTAssertEqual(defaults.object(forKey: VoiceCueSoundPlayer.userDefaultsKey) as? Bool, false)
        XCTAssertFalse(defaultPlayer.play(.stopListening, at: 20.0))
        defaultPlayer.waitForPendingPlayback()
        XCTAssertEqual(played.value, [.startListening])
        XCTAssertEqual(defaultPlayer.lastCuePlayedAt, 10.0, "Disabled play() must not advance lastCuePlayedAt")

        // New player with empty EnvConfig honors persisted UserDefaults = false.
        let persistedOffPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            playbackHandler: recorder
        )
        XCTAssertFalse(persistedOffPlayer.isEnabled)
        XCTAssertFalse(persistedOffPlayer.play(.interrupt, at: 30.0))
        persistedOffPlayer.waitForPendingPlayback()
        XCTAssertNil(persistedOffPlayer.lastCuePlayedAt)

        // Explicit EnvConfig override takes precedence over UserDefaults.
        let envDisabledPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [VoiceCueSoundPlayer.envKey: "0"]),
            userDefaults: defaults,
            playbackHandler: recorder
        )
        XCTAssertFalse(envDisabledPlayer.isEnabled)

        let envEnabledPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [VoiceCueSoundPlayer.envKey: "true"]),
            userDefaults: defaults,
            playbackHandler: recorder
        )
        XCTAssertTrue(envEnabledPlayer.isEnabled)
        XCTAssertTrue(envEnabledPlayer.play(.interrupt, at: 40.0))
        envEnabledPlayer.waitForPendingPlayback()
        XCTAssertEqual(played.value, [.startListening, .interrupt])
    }

    func testVoiceCueEchoGuardSuppressionWindowBoundariesAndReset() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let player = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            echoGuardPaddingSeconds: 0.120,
            playbackHandler: { _, _ in true }
        )

        XCTAssertNil(player.lastCuePlayedAt)
        XCTAssertFalse(player.isWithinEchoGuardWindow(now: 100.0))
        XCTAssertEqual(player.remainingEchoGuardSeconds(now: 100.0), 0.0, accuracy: 1e-9)

        let t0: CFAbsoluteTime = 1_000.0
        XCTAssertTrue(player.play(.startListening, at: t0))
        player.waitForPendingPlayback()
        let expectedWindow = VoiceCueKind.startListening.durationSeconds + 0.120 // 0.260s
        let expectedUntil = t0 + expectedWindow

        XCTAssertEqual(player.lastCuePlayedAt, t0)
        XCTAssertEqual(player.lastCueKind, .startListening)
        XCTAssertEqual(player.echoGuardUntil ?? -1, expectedUntil, accuracy: 1e-9)

        XCTAssertFalse(player.isWithinEchoGuardWindow(now: t0 - 0.001))
        XCTAssertTrue(player.isWithinEchoGuardWindow(now: t0))
        XCTAssertTrue(player.isWithinEchoGuardWindow(now: t0 + 0.140))
        XCTAssertTrue(player.isWithinEchoGuardWindow(now: expectedUntil - 0.001))
        XCTAssertEqual(player.remainingEchoGuardSeconds(now: t0 + 0.100), expectedWindow - 0.100, accuracy: 1e-6)

        // Exact expiry boundary and beyond must not remain suppressed.
        XCTAssertFalse(player.isWithinEchoGuardWindow(now: expectedUntil))
        XCTAssertFalse(player.isWithinEchoGuardWindow(now: expectedUntil + 0.500))
        XCTAssertEqual(player.remainingEchoGuardSeconds(now: expectedUntil), 0.0, accuracy: 1e-9)

        player.resetEchoGuard()
        XCTAssertNil(player.lastCuePlayedAt)
        XCTAssertNil(player.echoGuardUntil)
        XCTAssertFalse(player.isWithinEchoGuardWindow(now: t0 + 0.050))
    }

    func testVoiceCueRunsOffMainEnforcesLatestWinsGenerationGuardAndSkipsEchoGuardOnFailureOrDisable() throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        // 1. Strict latest-wins generation guard & off-main background queue execution.
        let serialQueue = DispatchQueue(label: "test.voicecue.latestwins")
        let gate = DispatchSemaphore(value: 0)
        let played = LockedBox<[VoiceCueKind]>([])
        let ranOnMainThread = LockedBox<Bool>(true)
        let fakeClock = LockedBox<CFAbsoluteTime>(100.0)

        let player = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            echoGuardPaddingSeconds: 0.120,
            playbackQueue: serialQueue,
            clock: { fakeClock.value },
            playbackHandler: { cue, _ in
                ranOnMainThread.value = Thread.isMainThread
                played.mutate { $0.append(cue) }
                // Advance simulated clock to model delayed Bluetooth HFP route switch before playback starts.
                fakeClock.value = 100.450
                return true
            }
        )

        // Hold the serial queue so both play() calls queue before execution starts.
        serialQueue.async {
            gate.wait()
        }
        XCTAssertTrue(player.play(.startListening))
        XCTAssertTrue(player.play(.stopListening))
        // Echo guard must NOT arm before playback actually executes.
        XCTAssertNil(player.lastCuePlayedAt)
        XCTAssertFalse(player.isWithinEchoGuardWindow(now: 100.0))

        gate.signal()
        player.waitForPendingPlayback()

        XCTAssertFalse(ranOnMainThread.value, "Playback must execute on background serial queue, never @MainActor")
        XCTAssertEqual(played.value, [.stopListening], "Superseded .startListening must be skipped (latest-wins)")
        XCTAssertEqual(player.lastCueKind, .stopListening)
        XCTAssertEqual(player.lastCuePlayedAt ?? -1, 100.450, accuracy: 1e-9, "Echo guard must start when playback begins")
        XCTAssertTrue(player.isWithinEchoGuardWindow(now: 100.550))

        // 2. Disabling while a cue is still queued must cancel playback and leave echoGuard untouched.
        let cancelQueue = DispatchQueue(label: "test.voicecue.disablecancel")
        let cancelGate = DispatchSemaphore(value: 0)
        let cancelledPlayed = LockedBox<[VoiceCueKind]>([])
        let cancelPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            playbackQueue: cancelQueue,
            playbackHandler: { cue, _ in
                cancelledPlayed.mutate { $0.append(cue) }
                return true
            }
        )
        cancelQueue.async {
            cancelGate.wait()
        }
        XCTAssertTrue(cancelPlayer.play(.startListening, at: 200.0))
        cancelPlayer.setEnabled(false)
        cancelGate.signal()
        cancelPlayer.waitForPendingPlayback()

        XCTAssertTrue(cancelledPlayed.value.isEmpty, "Queued cue must never play after setEnabled(false)")
        XCTAssertNil(cancelPlayer.lastCuePlayedAt)
        XCTAssertFalse(cancelPlayer.isWithinEchoGuardWindow(now: 200.0))

        // 3. Failed playback must NEVER arm echoGuardUntil (even when enabled and playback is attempted).
        let failingAttempted = LockedBox<Bool>(false)
        let failingPlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [VoiceCueSoundPlayer.envKey: "1"]),
            userDefaults: defaults,
            playbackHandler: { _, _ in
                failingAttempted.value = true
                return false
            }
        )
        XCTAssertTrue(failingPlayer.play(.interrupt, at: 500.0))
        failingPlayer.waitForPendingPlayback()

        XCTAssertTrue(failingAttempted.value, "Playback handler must have been invoked before returning failure")
        XCTAssertNil(failingPlayer.lastCuePlayedAt, "Failed playback must not set lastCuePlayedAt")
        XCTAssertNil(failingPlayer.echoGuardUntil, "Failed playback must not arm echoGuardUntil")
        XCTAssertFalse(failingPlayer.isWithinEchoGuardWindow(now: 500.0))
    }

    // MARK: - 2. GrowingComposerMetrics & IME-Safe GrowingComposerTextView

    func testGrowingComposerMetricsEmptyAndNarrowVsWideASCIIAccuracy() {
        let font = GrowingComposerMetrics.defaultFont()

        let empty = GrowingComposerMetrics.computeLayout(
            text: "",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertEqual(empty.width, 308)
        XCTAssertEqual(empty.height, 44)
        XCTAssertEqual(empty.lineCount, 1)
        XCTAssertEqual(empty.visibleLineCount, 1)
        XCTAssertFalse(empty.isScrollable)
        XCTAssertFalse(empty.isMultiline)

        // Same character count (24 chars), drastically different glyph widths!
        let narrowASCII = String(repeating: "i", count: 24)
        let wideASCII = String(repeating: "W", count: 24)

        let narrowLayout = GrowingComposerMetrics.computeLayout(
            text: narrowASCII,
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        let wideLayout = GrowingComposerMetrics.computeLayout(
            text: wideASCII,
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )

        XCTAssertEqual(narrowLayout.width, 308, "24 narrow 'i' glyphs must fit inside minWidth 308pt")
        XCTAssertEqual(narrowLayout.height, 44)
        XCTAssertEqual(narrowLayout.lineCount, 1)

        XCTAssertGreaterThan(
            wideLayout.width,
            narrowLayout.width + 40,
            "24 wide 'W' glyphs must trigger horizontal growth beyond 308pt based on true glyph width"
        )
        XCTAssertLessThanOrEqual(wideLayout.width, 384)

        // Longer wide text must cap at 384pt and wrap vertically.
        let wrappedWide = GrowingComposerMetrics.computeLayout(
            text: String(repeating: "W", count: 36),
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertEqual(wrappedWide.width, 384)
        XCTAssertGreaterThanOrEqual(wrappedWide.lineCount, 2)
        XCTAssertGreaterThan(wrappedWide.height, 44)
        XCTAssertTrue(wrappedWide.isMultiline)
    }

    func testGrowingComposerMetricsCJKHorizontalGrowthAndWrapping() {
        let font = GrowingComposerMetrics.defaultFont()

        let shortCJK = GrowingComposerMetrics.computeLayout(
            text: "打开天气",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertEqual(shortCJK.width, 308)
        XCTAssertEqual(shortCJK.height, 44)
        XCTAssertEqual(shortCJK.lineCount, 1)

        // 20 CJK full-width glyphs (~270pt) should smoothly expand line 1 horizontally between 308 and 384pt.
        let mediumCJK = GrowingComposerMetrics.computeLayout(
            text: "请帮我把今天下午的项目进度汇总整理好",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertGreaterThan(mediumCJK.width, 308)
        XCTAssertLessThanOrEqual(mediumCJK.width, 384)
        XCTAssertEqual(mediumCJK.height, 44)
        XCTAssertEqual(mediumCJK.lineCount, 1)

        // Long CJK text caps width at 384pt and expands vertically.
        let longCJK = GrowingComposerMetrics.computeLayout(
            text: "请帮我把今天下午的项目进度汇总整理成三点发到工作群里并顺便预约明天上午十点的复盘会议",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertEqual(longCJK.width, 384)
        XCTAssertGreaterThanOrEqual(longCJK.lineCount, 2)
        XCTAssertGreaterThan(longCJK.height, 44)
        XCTAssertTrue(longCJK.isMultiline)
    }

    func testGrowingComposerMetricsMultilineShiftEnterFourLineCapAndScrollActivation() {
        let font = GrowingComposerMetrics.defaultFont()

        // Trailing newline immediately after pressing Shift+Return must reserve line 2.
        let trailingNewline = GrowingComposerMetrics.computeLayout(
            text: "First line\n",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 4
        )
        XCTAssertEqual(trailingNewline.lineCount, 2)
        XCTAssertGreaterThan(trailingNewline.height, 44)
        XCTAssertFalse(trailingNewline.isScrollable)

        let l1 = GrowingComposerMetrics.computeLayout(text: "Line 1", font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)
        let l2 = GrowingComposerMetrics.computeLayout(text: "Line 1\nLine 2", font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)
        let l3 = GrowingComposerMetrics.computeLayout(text: "Line 1\nLine 2\nLine 3", font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)
        let l4 = GrowingComposerMetrics.computeLayout(text: "Line 1\nLine 2\nLine 3\nLine 4", font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)
        let l5 = GrowingComposerMetrics.computeLayout(text: "Line 1\nLine 2\nLine 3\nLine 4\nLine 5", font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)
        let l8 = GrowingComposerMetrics.computeLayout(text: (1...8).map { "Line \($0)" }.joined(separator: "\n"), font: font, minWidth: 308, maxWidth: 384, singleLineHeight: 44, maxLines: 4)

        XCTAssertEqual(l1.lineCount, 1)
        XCTAssertEqual(l2.lineCount, 2)
        XCTAssertEqual(l3.lineCount, 3)
        XCTAssertEqual(l4.lineCount, 4)
        XCTAssertEqual(l5.lineCount, 5)
        XCTAssertEqual(l8.lineCount, 8)

        // Monotonic vertical growth across lines 1..4 without scrolling.
        XCTAssertLessThan(l1.height, l2.height)
        XCTAssertLessThan(l2.height, l3.height)
        XCTAssertLessThan(l3.height, l4.height)
        XCTAssertFalse(l1.isScrollable)
        XCTAssertFalse(l2.isScrollable)
        XCTAssertFalse(l3.isScrollable)
        XCTAssertFalse(l4.isScrollable)

        // Beyond 4 lines, height stays strictly capped and internal vertical scrolling activates.
        XCTAssertEqual(l5.height, l4.height)
        XCTAssertEqual(l8.height, l4.height)
        XCTAssertEqual(l5.visibleLineCount, 4)
        XCTAssertEqual(l8.visibleLineCount, 4)
        XCTAssertTrue(l5.isScrollable)
        XCTAssertTrue(l8.isScrollable)
        XCTAssertGreaterThan(l5.contentHeight, l4.contentHeight)

        // Configurable maxLines = 3 caps at line 3 and enables scroll on line 4.
        let cappedAt3 = GrowingComposerMetrics.computeLayout(
            text: "Line 1\nLine 2\nLine 3\nLine 4",
            font: font,
            minWidth: 308,
            maxWidth: 384,
            singleLineHeight: 44,
            maxLines: 3
        )
        XCTAssertEqual(cappedAt3.height, l3.height)
        XCTAssertEqual(cappedAt3.visibleLineCount, 3)
        XCTAssertTrue(cappedAt3.isScrollable)
    }

    func testGrowingComposerKeyPolicyGuardsIMECompositionAndModifiers() {
        // Active IME composition (`hasMarkedText == true`) MUST NEVER submit or escape prematurely.
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Return), modifiers: [], hasMarkedText: true),
            .passThroughToIME
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_ANSI_KeypadEnter), modifiers: [], hasMarkedText: true),
            .passThroughToIME
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: true),
            .passThroughToIME
        )

        // Non-IME Return submits; Shift+Return and Option+Return insert newline; Escape invokes onEscape.
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Return), modifiers: [], hasMarkedText: false),
            .submit
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_ANSI_KeypadEnter), modifiers: [], hasMarkedText: false),
            .submit
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Return), modifiers: [.shift], hasMarkedText: false),
            .insertNewline
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Return), modifiers: [.option], hasMarkedText: false),
            .insertNewline
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_Escape), modifiers: [], hasMarkedText: false),
            .escape
        )
        XCTAssertEqual(
            GrowingComposerKeyPolicy.decide(keyCode: UInt16(kVK_ANSI_A), modifiers: [], hasMarkedText: false),
            .passThrough
        )
    }

    @MainActor
    func testLiveGrowingComposerTextViewIMEMarkedTextPreventsSubmitAndSupportsShiftEnterEscapeAndFocus() throws {
        _ = NSApplication.shared

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let textView = GrowingComposerTextView(frame: NSRect(x: 0, y: 0, width: 320, height: 44))
        textView.font = GrowingComposerMetrics.defaultFont()
        window.contentView = textView
        window.makeFirstResponder(textView)

        var submitted: [String] = []
        var escapeCount = 0
        var releaseFocusCount = 0
        textView.onSubmitRequested = { submitted.append($0) }
        textView.onEscapeRequested = { escapeCount += 1 }
        textView.onReleaseFocusRequested = { releaseFocusCount += 1 }

        // 1. Active Chinese Pinyin IME composition (`hasMarkedText() == true`): Return MUST NOT submit.
        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText(), "setMarkedText must activate IME composition state")

        let returnDuringIME = try makeKeyEvent(
            keyCode: UInt16(kVK_Return),
            characters: "\r",
            windowNumber: window.windowNumber
        )
        textView.keyDown(with: returnDuringIME)
        XCTAssertTrue(submitted.isEmpty, "Pressing Return while IME has marked text must NEVER submit")

        // 2. Commit IME text, then press Shift+Return and Option+Return -> insert newlines instead of submitting.
        textView.unmarkText()
        textView.string = "你好"
        textView.setSelectedRange(NSRange(location: 2, length: 0))
        XCTAssertFalse(textView.hasMarkedText())

        let shiftReturn = try makeKeyEvent(
            keyCode: UInt16(kVK_Return),
            characters: "\r",
            modifiers: [.shift],
            windowNumber: window.windowNumber
        )
        textView.keyDown(with: shiftReturn)
        XCTAssertTrue(submitted.isEmpty, "Shift+Return must insert newline rather than submit")
        XCTAssertEqual(textView.string, "你好\n")

        let optionReturn = try makeKeyEvent(
            keyCode: UInt16(kVK_Return),
            characters: "\r",
            modifiers: [.option],
            windowNumber: window.windowNumber
        )
        textView.keyDown(with: optionReturn)
        XCTAssertTrue(submitted.isEmpty, "Option+Return must insert newline rather than submit")
        XCTAssertEqual(textView.string, "你好\n\n")

        // 3. Escape triggers onEscape while keeping draft intact.
        let escapeEvent = try makeKeyEvent(
            keyCode: UInt16(kVK_Escape),
            characters: "\u{1B}",
            windowNumber: window.windowNumber
        )
        textView.keyDown(with: escapeEvent)
        XCTAssertEqual(escapeCount, 1)
        XCTAssertEqual(textView.string, "你好\n\n", "Escape must keep draft intact unless caller clears it")

        // 4. Plain Return with keepFocusAfterSubmit = false submits and releases focus.
        textView.keepFocusAfterSubmit = false
        let plainReturn = try makeKeyEvent(
            keyCode: UInt16(kVK_Return),
            characters: "\r",
            windowNumber: window.windowNumber
        )
        textView.keyDown(with: plainReturn)
        XCTAssertEqual(submitted, ["你好"])
        XCTAssertEqual(releaseFocusCount, 1)

        // 5. Plain Return with keepFocusAfterSubmit = true submits without releasing focus.
        textView.keepFocusAfterSubmit = true
        textView.string = "继续下一条"
        window.makeFirstResponder(textView)
        textView.keyDown(with: plainReturn)
        XCTAssertEqual(submitted, ["你好", "继续下一条"])
        XCTAssertEqual(releaseFocusCount, 1, "keepFocusAfterSubmit=true must retain focus for rapid typing")
    }

    @MainActor
    func testGrowingComposerEditorFirstMountFocusTokenAppliesOnWindowAttach() {
        _ = NSApplication.shared

        var draft = ""
        let editor = GrowingComposerEditor(
            text: Binding(get: { draft }, set: { draft = $0 }),
            focusRequestToken: 3,
            onSubmit: { _ in }
        )
        let coordinator = editor.makeCoordinator()
        XCTAssertEqual(
            coordinator.lastHandledFocusToken,
            0,
            "Coordinator must initialize lastHandledFocusToken to 0 so initial focusRequestToken > 0 is never swallowed"
        )

        let textView = GrowingComposerTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        coordinator.textView = textView

        // Before the view is attached to an NSWindow, focus request must be latched as pending.
        coordinator.applyPendingFocusIfNeeded(token: editor.focusRequestToken)
        XCTAssertEqual(coordinator.lastHandledFocusToken, 3)
        XCTAssertTrue(textView.pendingFocusOnWindowAttach)

        // Attaching to a window triggers viewDidMoveToWindow() and claims first responder cleanly.
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 140),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = textView
        XCTAssertFalse(textView.pendingFocusOnWindowAttach)
        XCTAssertTrue(window.firstResponder === textView, "First-mount focus token must focus editor on window attach")

        // A zero initial token must NOT arm deferred focus.
        let idleEditor = GrowingComposerEditor(
            text: Binding(get: { draft }, set: { draft = $0 }),
            focusRequestToken: 0,
            onSubmit: { _ in }
        )
        let idleCoordinator = idleEditor.makeCoordinator()
        let idleTextView = GrowingComposerTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        idleCoordinator.textView = idleTextView
        idleCoordinator.applyPendingFocusIfNeeded(token: 0)
        XCTAssertFalse(idleTextView.pendingFocusOnWindowAttach)
    }

    @MainActor
    func testGrowingComposerEditorIMEMarkedTextHeightConstrainedProposalExternalClearAndUnmarkSync() {
        _ = NSApplication.shared

        var boundText = ""
        let editor = GrowingComposerEditor(
            text: Binding(get: { boundText }, set: { boundText = $0 }),
            onSubmit: { _ in }
        )
        let coordinator = editor.makeCoordinator()
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        let textView = GrowingComposerTextView(frame: NSRect(x: 0, y: 0, width: 240, height: 44))
        textView.font = GrowingComposerMetrics.defaultFont()
        scrollView.documentView = textView
        coordinator.scrollView = scrollView
        coordinator.textView = textView
        coordinator.bindCallbacks(on: textView)

        // 1. Multi-line IME marked text while boundText is still empty must expand preferred height beyond 44pt.
        let longMarkedCJK = "请帮我把今天下午的项目进度汇总整理成三点发到工作群里并顺便预约明天上午十点的复盘会议"
        textView.setMarkedText(
            longMarkedCJK,
            selectedRange: NSRange(location: (longMarkedCJK as NSString).length, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())
        XCTAssertEqual(boundText, "", "Uncommitted marked text must not pollute binding before commit")

        let markedSize = coordinator.preferredSize(for: ProposedViewSize(width: nil, height: nil))
        XCTAssertGreaterThan(
            markedSize.height,
            44,
            "sizeThatFits must measure live textView.string so multi-line IME marked text is never clipped at 44pt"
        )

        // 2. unmarkText() commit must sync committed text back to SwiftUI Binding even without textDidChange.
        textView.unmarkText()
        XCTAssertFalse(textView.hasMarkedText())
        XCTAssertEqual(boundText, longMarkedCJK, "unmarkText() must sync committed IME text back to Binding")
        XCTAssertEqual(coordinator.lastSyncedBindingText, longMarkedCJK)

        // 3. Constrained proposal.width narrower than ideal width must report wrapped multi-line height.
        boundText = "Hello world from Copilot Skydive"
        coordinator.syncFromExternalBinding(boundText, textView: textView)
        let unconstrained = coordinator.preferredSize(for: ProposedViewSize(width: nil, height: nil))
        let narrowConstrained = coordinator.preferredSize(for: ProposedViewSize(width: 110, height: nil))
        XCTAssertEqual(unconstrained.height, 44)
        XCTAssertGreaterThan(
            narrowConstrained.height,
            44,
            "sizeThatFits must respect constrained proposal.width so narrow containers grow vertically instead of clipping"
        )

        // 4. External programmatic clear while IME has marked text must discard zombie marked text.
        textView.setMarkedText(
            "nihao",
            selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        XCTAssertTrue(textView.hasMarkedText())

        // Unrelated SwiftUI redraw with unchanged external binding must preserve active IME composition.
        coordinator.syncFromExternalBinding(boundText, textView: textView)
        XCTAssertTrue(textView.hasMarkedText(), "Unchanged external binding must not interrupt active IME")

        // External clear changes binding from non-empty -> empty and must discard zombie marked text cleanly.
        boundText = ""
        coordinator.syncFromExternalBinding("", textView: textView)
        XCTAssertFalse(textView.hasMarkedText(), "External clear must discard active IME marked text")
        XCTAssertEqual(textView.string, "", "External clear must leave textView cleanly empty with no zombie marked text")
        XCTAssertEqual(coordinator.lastSyncedBindingText, "")
    }

    // MARK: - 3. SubmittedInkEffect & SubmittedInkCurve

    func testSubmittedInkCurveNormalMotionBoundariesAndZeroFPSCompletion() {
        let duration = SubmittedInkCurve.defaultDuration // 280ms

        let atStart = SubmittedInkCurve.evaluate(elapsed: 0.0, duration: duration, reduceMotion: false)
        XCTAssertEqual(atStart.progress, 0.0, accuracy: 1e-9)
        XCTAssertEqual(atStart.opacity, 1.0, accuracy: 1e-9)
        XCTAssertEqual(atStart.offsetY, 0.0, accuracy: 1e-9)
        XCTAssertEqual(atStart.blurRadius, 0.0, accuracy: 1e-9)
        XCTAssertEqual(atStart.scale, 1.0, accuracy: 1e-9)
        XCTAssertFalse(atStart.isFinished)

        let beforeStart = SubmittedInkCurve.evaluate(elapsed: -0.05, duration: duration, reduceMotion: false)
        XCTAssertEqual(beforeStart, atStart)

        let atMid = SubmittedInkCurve.evaluate(elapsed: duration * 0.5, duration: duration, reduceMotion: false)
        XCTAssertEqual(atMid.progress, 0.5, accuracy: 1e-9)
        XCTAssertGreaterThan(atMid.opacity, 0.0)
        XCTAssertLessThan(atMid.opacity, 1.0)
        XCTAssertLessThan(atMid.offsetY, 0.0, "Normal motion must drift upward (negative Y)")
        XCTAssertGreaterThan(atMid.blurRadius, 0.0, "Normal motion must apply soft dissolve blur")
        XCTAssertLessThan(atMid.scale, 1.0)
        XCTAssertFalse(atMid.isFinished)

        // Monotonic progression across quarter steps up to completion.
        let samples = [0.0, 0.07, 0.14, 0.21, 0.28].map {
            SubmittedInkCurve.evaluate(elapsed: $0, duration: duration, reduceMotion: false)
        }
        for idx in 1..<samples.count {
            XCTAssertLessThan(samples[idx].opacity, samples[idx - 1].opacity)
            XCTAssertLessThan(samples[idx].offsetY, samples[idx - 1].offsetY)
            XCTAssertGreaterThan(samples[idx].blurRadius, samples[idx - 1].blurRadius)
        }

        let atEnd = SubmittedInkCurve.evaluate(elapsed: duration, duration: duration, reduceMotion: false)
        XCTAssertEqual(atEnd.progress, 1.0, accuracy: 1e-9)
        XCTAssertEqual(atEnd.opacity, 0.0, accuracy: 1e-9)
        XCTAssertEqual(atEnd.offsetY, -SubmittedInkCurve.maxUpwardDriftPoints, accuracy: 1e-9)
        XCTAssertEqual(atEnd.blurRadius, SubmittedInkCurve.maxBlurRadius, accuracy: 1e-9)
        XCTAssertTrue(atEnd.isFinished, "At t == duration overlay must signal completion for 0 FPS unmount")

        let afterEnd = SubmittedInkCurve.evaluate(elapsed: duration + 0.5, duration: duration, reduceMotion: false)
        XCTAssertEqual(afterEnd, atEnd)
        XCTAssertTrue(afterEnd.isFinished)
    }

    func testSubmittedInkCurveReduceMotionDegradesTo120msOpacityFadeWithZeroDriftAndBlur() {
        let defaultDuration = SubmittedInkCurve.defaultDuration // 280ms input degrades to 120ms under reduceMotion
        XCTAssertEqual(
            SubmittedInkCurve.effectiveDuration(duration: defaultDuration, reduceMotion: true),
            0.120,
            accuracy: 1e-9
        )

        let start = SubmittedInkCurve.evaluate(elapsed: 0.0, duration: defaultDuration, reduceMotion: true)
        XCTAssertEqual(start.progress, 0.0, accuracy: 1e-9)
        XCTAssertEqual(start.opacity, 1.0, accuracy: 1e-9)
        XCTAssertEqual(start.offsetY, 0.0, accuracy: 1e-9)
        XCTAssertEqual(start.blurRadius, 0.0, accuracy: 1e-9)
        XCTAssertEqual(start.scale, 1.0, accuracy: 1e-9)
        XCTAssertFalse(start.isFinished)

        let mid = SubmittedInkCurve.evaluate(elapsed: 0.060, duration: defaultDuration, reduceMotion: true)
        XCTAssertEqual(mid.progress, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mid.opacity, 0.5, accuracy: 1e-9)
        XCTAssertEqual(mid.offsetY, 0.0, accuracy: 1e-9, "reduceMotion must have zero drift")
        XCTAssertEqual(mid.blurRadius, 0.0, accuracy: 1e-9, "reduceMotion must have zero blur")
        XCTAssertEqual(mid.scale, 1.0, accuracy: 1e-9, "reduceMotion must keep unit scale")
        XCTAssertFalse(mid.isFinished)

        let end = SubmittedInkCurve.evaluate(elapsed: 0.120, duration: defaultDuration, reduceMotion: true)
        XCTAssertEqual(end.progress, 1.0, accuracy: 1e-9)
        XCTAssertEqual(end.opacity, 0.0, accuracy: 1e-9)
        XCTAssertEqual(end.offsetY, 0.0, accuracy: 1e-9)
        XCTAssertEqual(end.blurRadius, 0.0, accuracy: 1e-9)
        XCTAssertEqual(end.scale, 1.0, accuracy: 1e-9)
        XCTAssertTrue(end.isFinished, "reduceMotion must finish cleanly at 120ms for 0 FPS unmount")
    }

    func testSubmittedInkCurveFailsClosedOnInvalidDurationOrNonFiniteElapsed() {
        let zeroDuration = SubmittedInkCurve.evaluate(elapsed: 0.05, duration: 0.0, reduceMotion: false)
        XCTAssertTrue(zeroDuration.isFinished)
        XCTAssertEqual(zeroDuration.opacity, 0.0, accuracy: 1e-9)

        let nanElapsed = SubmittedInkCurve.evaluate(elapsed: .nan, duration: 0.28, reduceMotion: false)
        XCTAssertTrue(nanElapsed.isFinished)
        XCTAssertEqual(nanElapsed.opacity, 0.0, accuracy: 1e-9)
    }

    // MARK: - 4. DesktopSession VoiceCue Lifecycle, Echo-Guard Suppression & Toggle Sync

    private actor VoiceCueSessionMockTransport: RealtimeTransport {
        private(set) var appendedChunks: [Data] = []
        func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) async {}
        func connect() async throws {}
        func disconnect() async {}
        func connected() async -> Bool { true }
        func appendAudioPCM16(_ pcmData: Data) async { appendedChunks.append(pcmData) }
        func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {}
        func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {}
        func createResponse() async throws {}
        func cancelResponse() async {}
    }

    @MainActor
    func testDesktopSessionVoiceCueLifecycleEchoGuardAndAppStateToggle() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let playedCues = LockedBox<[VoiceCueKind]>([])
        let fakeClock = LockedBox<CFAbsoluteTime>(1000.0)
        let cuePlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            echoGuardPaddingSeconds: 0.120,
            clock: { fakeClock.value },
            playbackHandler: { cue, _ in
                playedCues.mutate { $0.append(cue) }
                return true
            }
        )

        let state = AppState(userDefaults: defaults)
        let transport = VoiceCueSessionMockTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            voiceCuePlayer: cuePlayer,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                micPermission: { true },
                audioStart: {}
            )
        )

        // 1. startVoiceSession plays ultra-short .startListening (<=85ms) & synchronously pre-arms brief visual meter guard.
        session.startVoiceSession()
        let started = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(started)
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(playedCues.value, [.startListening])
        XCTAssertTrue(session.shouldSuppressVisualMeterForVoiceCue(now: 1000.05))

        // During the brief ~90ms chime window:
        // (a) Short speech PCM chunks (e.g. "上" / "右") MUST NEVER be dropped from VAD/ASR uplink!
        // (b) Visual audioMeter feeds (0, 0) instead of bouncing on chime audio or freezing a prior reading!
        state.audioMeter.update(rms: 0.45, peak: 0.70)
        XCTAssertEqual(state.audioRMS, 0.45, accuracy: 0.01)
        session.audio.onPCMChunk?(Data([0x10, 0x20, 0x30, 0x40]))
        session.audio.onAudioLevel?(0.45, 0.70)
        let deliveredImmediate = await waitUntil { await transport.appendedChunks.count == 1 && state.audioRMS == 0.0 }
        XCTAssertTrue(
            deliveredImmediate,
            "Immediate short-speech PCM chunks must reach transport right after .startListening while visual meter settles to 0"
        )

        // After brief ~90ms visual guard expires: audio meter resumes reacting normally.
        fakeClock.value = 1000.15
        XCTAssertFalse(session.shouldSuppressVisualMeterForVoiceCue())
        session.audio.onPCMChunk?(Data([0x01, 0x02, 0x03, 0x04]))
        session.audio.onAudioLevel?(0.25, 0.40)
        let forwarded = await waitUntil { await transport.appendedChunks.count == 2 && state.audioRMS > 0.2 }
        XCTAssertTrue(forwarded)

        // 2. interrupt() resets any elevated meter (0.45 -> 0.0), feeds (0,0) during interrupt cue, and plays .interrupt.
        state.phase = .working
        session.interrupt()
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(playedCues.value, [.startListening, .interrupt])
        XCTAssertEqual(state.audioRMS, 0.0, accuracy: 1e-6, "interrupt() must not leave audioMeter frozen at pre-interrupt RMS")

        // 3. stopVoiceSession() plays .stopListening once (redundant stop when idle does not replay).
        session.stopVoiceSession(triggerConsolidation: false)
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(playedCues.value, [.startListening, .interrupt, .stopListening])

        session.stopVoiceSession(triggerConsolidation: false)
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(playedCues.value, [.startListening, .interrupt, .stopListening])

        // 4. shutdown() must NEVER play a stray voice cue on app termination.
        session.startVoiceSession()
        let startedBeforeShutdown = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(startedBeforeShutdown)
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(playedCues.value, [.startListening, .interrupt, .stopListening, .startListening])
        session.shutdown()
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(
            playedCues.value,
            [.startListening, .interrupt, .stopListening, .startListening],
            "shutdown() must silence stop/interrupt cues so quitting never plays a stray chime"
        )

        // 5. Composer context menu toggle (`state.voiceCueSoundsEnabled`) syncs directly into session.voiceCuePlayer.
        state.voiceCueSoundsEnabled = false
        XCTAssertFalse(cuePlayer.isEnabled)
        session.startVoiceSession()
        let restarted = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(restarted)
        cuePlayer.waitForPendingPlayback()
        XCTAssertEqual(
            playedCues.value,
            [.startListening, .interrupt, .stopListening, .startListening],
            "Disabled voice cues must stay silent"
        )
        session.stopVoiceSession(triggerConsolidation: false)
    }

    @MainActor
    func testStopAllCancelsActiveTaskEvenWhileMutedPlaysSingleCueAndMutedStopRestartUnmutesAudioEngine() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let playedCues = LockedBox<[VoiceCueKind]>([])
        let cuePlayer = VoiceCueSoundPlayer(
            config: EnvConfig(values: [:]),
            userDefaults: defaults,
            playbackHandler: { cue, _ in
                playedCues.mutate { $0.append(cue) }
                return true
            }
        )

        let state = AppState(userDefaults: defaults)
        let transport = VoiceCueSessionMockTransport()
        let session = DesktopSession(
            state: state,
            realtime: transport,
            voiceCuePlayer: cuePlayer,
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: DesktopEnvironment(
                micPermission: { true },
                audioStart: {}
            )
        )
        state.onStopAll = { [weak session] in
            session?.stopAll(triggerConsolidation: false)
        }

        // 1. Muted -> Stop -> Start MUST explicitly reset audio.muted == false so PCM frames are never dropped silently.
        session.startVoiceSession()
        let started1 = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(started1)
        session.toggleMute()
        XCTAssertTrue(state.isMuted)
        XCTAssertTrue(session.audio.muted)

        session.stopVoiceSession(triggerConsolidation: false)
        XCTAssertFalse(state.isMuted)
        XCTAssertFalse(session.audio.muted, "stopVoiceSession must reset AudioCaptureEngine muted state")

        // Simulate stale muted AudioCaptureEngine right before restart as belt-and-suspenders check.
        session.audio.setMuted(true)
        session.startVoiceSession()
        let started2 = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(started2)
        XCTAssertFalse(session.audio.muted, "startVoiceSession must explicitly unmute AudioCaptureEngine")

        // 2. Active task + muted (even if phase were forced to .muted): clicking Status Pill Stop via stopAll()
        //    MUST cancel the active command runner/turn, stop voice, return cleanly to Idle, and play AT MOST ONE cue (.interrupt).
        cuePlayer.waitForPendingPlayback()
        playedCues.mutate { $0.removeAll() }

        session.submitTextPrompt("测试任务")
        session.dispatchEventForTesting(.responseCreated)
        session.dispatchEventForTesting(.assistantTextDelta("sleep 5000\n"))
        let runnerStarted = await waitUntil { session.isCommandRunnerActive }
        XCTAssertTrue(runnerStarted)

        // Mute while active task is running; even if UI phase is mutated to .muted, stopAll() inspects real execution state.
        session.toggleMute()
        XCTAssertTrue(state.isMuted)
        state.phase = .muted

        NativeHUDInteraction.handleStopButtonTap(state: state)
        cuePlayer.waitForPendingPlayback()

        XCTAssertFalse(session.isCommandRunnerActive, "stopAll() must cancel active command runner even when muted")
        XCTAssertFalse(state.isVoiceActive, "stopAll() must stop active voice capture")
        XCTAssertFalse(state.isMuted)
        XCTAssertFalse(session.audio.muted)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(SkydiveHUDMode.resolve(for: state), .idleCapsule)
        XCTAssertEqual(
            playedCues.value,
            [.interrupt],
            "stopAll() cancelling an active task while voice is active must play exactly ONE cue (.interrupt)"
        )

        // 3. stopAll() during pure Listening (no active task) plays exactly ONE cue (.stopListening) and returns to Idle.
        session.startVoiceSession()
        let started3 = await waitUntil { state.isVoiceActive && state.statusText == "正在聆听…" }
        XCTAssertTrue(started3)
        cuePlayer.waitForPendingPlayback()
        playedCues.mutate { $0.removeAll() }

        NativeHUDInteraction.handleStopButtonTap(state: state)
        cuePlayer.waitForPendingPlayback()
        XCTAssertFalse(state.isVoiceActive)
        XCTAssertEqual(state.phase, .idle)
        XCTAssertEqual(playedCues.value, [.stopListening])
    }

    @MainActor
    func testKeepFocusAfterSubmitReleasesFocusBeforeExternalOSKeyboardActions() async throws {
        let (defaults, cleanup) = try makeIsolatedDefaults()
        defer { cleanup() }

        let state = AppState(userDefaults: defaults)
        state.keepFocusAfterSubmit = true
        state.isTextComposing = true

        let releaseEvents = LockedBox<[String]>([])
        state.onReleaseFocus = {
            releaseEvents.mutate { $0.append("releaseFocus") }
            state.isTextComposing = false
        }

        let env = DesktopEnvironment(
            textAction: { text in
                releaseEvents.mutate { $0.append("text:\(text)") }
                return (ok: true, error: nil)
            },
            pressKeysAction: { key, _ in
                releaseEvents.mutate { $0.append("press:\(key)") }
                return true
            },
            symbolicShortcut: { name in
                releaseEvents.mutate { $0.append("hotkey:\(name)") }
                return (ok: true, detail: "ok")
            }
        )
        let session = DesktopSession(
            state: state,
            realtime: VoiceCueSessionMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false),
            environment: env
        )

        // 1. External OS `text` command MUST invoke onReleaseFocus BEFORE typing keystrokes.
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .text, text: "hello")
        )
        XCTAssertEqual(releaseEvents.value, ["releaseFocus", "text:hello"])
        XCTAssertFalse(state.isTextComposing)

        // 2. External OS `press` command with keepFocusAfterSubmit=true also releases focus first.
        releaseEvents.mutate { $0.removeAll() }
        state.isTextComposing = true
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .press, keyToken: "return")
        )
        XCTAssertEqual(releaseEvents.value, ["releaseFocus", "press:return"])
        XCTAssertFalse(state.isTextComposing)

        // 3. External OS `hotkey` command also releases focus first.
        releaseEvents.mutate { $0.removeAll() }
        state.isTextComposing = true
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "spotlight")
        )
        XCTAssertEqual(releaseEvents.value, ["releaseFocus", "hotkey:spotlight"])
        XCTAssertFalse(state.isTextComposing)

        // 4. Keyboard `hold` releases focus when live focus predicate reports panel is key (even if isTextComposing is false).
        releaseEvents.mutate { $0.removeAll() }
        var simulatedPanelKey = true
        state.isTextComposing = false
        state.isComposerHoldingKeyboardFocus = { simulatedPanelKey }
        state.onReleaseFocus = {
            releaseEvents.mutate { $0.append("releaseFocus") }
            state.isTextComposing = false
            simulatedPanelKey = false
        }
        let holdSession = DesktopSession(
            state: state,
            realtime: VoiceCueSessionMockTransport(),
            telemetry: TelemetryLogger(enabledOverride: false)
        )
        holdSession.executeCommandOverrideForTesting = { cmd in
            releaseEvents.mutate { $0.append("hold:\(cmd.keyToken ?? "")") }
            return DesktopInput.CompletedCommand(command: cmd, summary: "held")
        }
        _ = try await holdSession.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hold, keyToken: "cmd")
        )
        XCTAssertEqual(releaseEvents.value, ["releaseFocus", "hold:cmd"])
        XCTAssertFalse(simulatedPanelKey)

        // 5. Multi-step sequence `hotkey spotlight -> text -> press enter` with keepFocusAfterSubmit=true
        //    MUST release focus ONLY ONCE on step 1 and NEVER re-invoke onReleaseFocus on step 2 or 3
        //    (otherwise Spotlight would lose focus before text/enter execute!).
        releaseEvents.mutate { $0.removeAll() }
        state.keepFocusAfterSubmit = true
        state.isTextComposing = true
        simulatedPanelKey = true
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .hotkey, hotkeyName: "spotlight")
        )
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .text, text: "Calculator")
        )
        _ = try await session.executeSingleCommandForTesting(
            SkydiveAppEvent.Command(kind: .press, keyToken: "return")
        )
        XCTAssertEqual(
            releaseEvents.value,
            ["releaseFocus", "hotkey:spotlight", "text:Calculator", "press:return"],
            "onReleaseFocus must fire ONLY once while Composer holds focus, never stealing focus from Spotlight on steps 2 & 3"
        )
    }
}
