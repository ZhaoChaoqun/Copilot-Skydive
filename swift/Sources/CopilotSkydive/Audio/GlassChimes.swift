import AVFoundation
import Foundation

/// Synthesizes original, crisp Liquid-Glass inspired audio chimes completely in memory
/// via `AVAudioEngine` (zero third-party sound files).
public final class GlassChimes: @unchecked Sendable {
    public static let shared = GlassChimes()

    public enum Cue {
        case start     // subtle ascending dual-harmonic glass shimmer
        case stop      // soft descending crystalline release
        case submit    // crisp high tap confirmation
        case click     // gentle tactile pop
    }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1)!
    private var prepared = false
    private let queue = DispatchQueue(label: "com.copilot.skydive.chimes")

    private init() {}

    public func play(_ cue: Cue) {
        queue.async { [weak self] in
            self?.playSync(cue)
        }
    }

    private func ensurePrepared() -> Bool {
        if prepared && engine.isRunning { return true }
        if !prepared {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0.28
            prepared = true
        }
        do {
            if !engine.isRunning {
                try engine.start()
            }
            return true
        } catch {
            return false
        }
    }

    private func playSync(_ cue: Cue) {
        guard ensurePrepared() else { return }
        let buffer = synthesize(cue)
        if !player.isPlaying {
            player.play()
        }
        player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
    }

    private func synthesize(_ cue: Cue) -> AVAudioPCMBuffer {
        let sr = format.sampleRate
        let duration: Double
        switch cue {
        case .start:  duration = 0.24
        case .stop:   duration = 0.20
        case .submit: duration = 0.14
        case .click:  duration = 0.08
        }
        let n = AVAudioFrameCount(sr * duration)
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: n)!
        buf.frameLength = n
        guard let dst = buf.floatChannelData?[0] else { return buf }

        for i in 0..<Int(n) {
            let t = Double(i) / sr
            let sample: Double
            switch cue {
            case .start:
                let env1 = exp(-t * 14.0) * min(1.0, t / 0.008)
                let env2 = t > 0.055 ? exp(-(t - 0.055) * 13.0) * min(1.0, (t - 0.055) / 0.008) : 0
                sample = 0.55 * env1 * sin(2 * .pi * 659.25 * t)
                       + 0.22 * env1 * sin(2 * .pi * 1318.5 * t)
                       + 0.50 * env2 * sin(2 * .pi * 880.0 * t)
                       + 0.18 * env2 * sin(2 * .pi * 1760.0 * t)
            case .stop:
                let env1 = exp(-t * 16.0) * min(1.0, t / 0.006)
                let env2 = t > 0.045 ? exp(-(t - 0.045) * 15.0) * min(1.0, (t - 0.045) / 0.006) : 0
                sample = 0.50 * env1 * sin(2 * .pi * 622.25 * t)
                       + 0.45 * env2 * sin(2 * .pi * 440.0 * t)
            case .submit:
                let env = exp(-t * 24.0) * min(1.0, t / 0.004)
                sample = 0.50 * env * (sin(2 * .pi * 1046.5 * t) + 0.35 * sin(2 * .pi * 1567.98 * t))
            case .click:
                let env = exp(-t * 40.0) * min(1.0, t / 0.002)
                sample = 0.35 * env * sin(2 * .pi * 920.0 * t)
            }
            dst[i] = Float(sample * 0.45)
        }
        return buf
    }
}
