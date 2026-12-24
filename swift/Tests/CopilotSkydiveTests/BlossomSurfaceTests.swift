import AppKit
import CoreGraphics
import Metal
import simd
import XCTest
@testable import CopilotSkydive

final class BlossomSurfaceTests: XCTestCase {
    @MainActor
    func testRuntimeShaderCompilesOnMetal() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let library = try device.makeLibrary(source: BlossomMetalRenderer.shaderSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: "blossomVertex"))
        XCTAssertNotNil(library.makeFunction(name: "blossomFragment"))
    }

    @MainActor
    func testPipelineStateIsCachedAcrossRendererInstances() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { throw XCTSkip("Metal device unavailable") }
        let first = try XCTUnwrap(BlossomMetalRenderer(device: device))
        let second = try XCTUnwrap(BlossomMetalRenderer(device: device))
        XCTAssertEqual(ObjectIdentifier(first.pipeline as AnyObject), ObjectIdentifier(second.pipeline as AnyObject))
    }

    @MainActor
    func testOffscreenBlossomHasTransparentEdgesAndStationaryReducedMotionLighting() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try XCTUnwrap(BlossomMetalRenderer(device: device))
        let size = 96
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let state = BlossomSurfaceState(blossomProgress: 1, isVoiceActive: true, reduceMotion: true)
        var engine = BlossomAcousticEngine()

        @MainActor func render() throws -> [SIMD4<UInt8>] {
            let buffer = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            renderer.encode(
                into: buffer, texture: texture, size: CGSize(width: size, height: size),
                state: state, acoustics: engine, press: 0
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: size * size)
            texture.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            return pixels
        }

        let quiet = try render()
        XCTAssertEqual(quiet[0], .zero)
        XCTAssertGreaterThan(quiet[(size * size + size) / 2].w, 230)
        XCTAssertTrue(quiet.contains { $0.w > 0 && $0.w < 200 })
        XCTAssertTrue(quiet.allSatisfy { max($0.x, $0.y, $0.z) <= $0.w })

        engine.step(dt: 1, voiceLevel: 1, isVoiceActive: true, isWorking: false, reduceMotion: true)
        let speaking = try render()
        XCTAssertNotEqual(quiet, speaking)
        // The silhouette must be identical, and the light must only brighten
        // existing colors. Even a small rotation darkens part of a dye front.
        XCTAssertTrue(zip(quiet, speaking).allSatisfy { a, b in
            a.w == b.w && a.x <= b.x && a.y <= b.y && a.z <= b.z
        })
    }

    @MainActor
    func testCompactBoundsFitScalePreservesAASkirtAndNeutralIdleAndWorkingBargeIn() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try XCTUnwrap(BlossomMetalRenderer(device: device))
        let size = 68
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        descriptor.storageMode = .shared
        descriptor.usage = .renderTarget
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))

        @MainActor func render(_ state: BlossomSurfaceState, acoustics: BlossomAcousticEngine = .init()) throws -> [SIMD4<UInt8>] {
            let buffer = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            renderer.encode(
                into: buffer, texture: texture, size: CGSize(width: size, height: size),
                state: state, acoustics: acoustics, press: 0
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: size * size)
            texture.getBytes(&pixels, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            return pixels
        }

        // Compact 68x68 viewport with diameter 68 must fit the r=1.08 AA skirt cleanly without clipping.
        let idleDark = try render(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isDarkAppearance: true))
        for edge in [size / 2, (size - 1) * size + size / 2, (size / 2) * size, (size / 2) * size + (size - 1)] {
            XCTAssertEqual(idleDark[edge].w, 0)
        }

        // Idle neutral glass stays calm and low-chroma compared to vibrant Listening.
        let center = (size / 2) * size + size / 2
        func chroma(_ p: SIMD4<UInt8>) -> Int { Int(max(p.x, p.y, p.z)) - Int(min(p.x, p.y, p.z)) }
        let idleSpread = chroma(idleDark[center])
        let listeningDark = try render(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isVoiceActive: true, isDarkAppearance: true))
        XCTAssertLessThan(idleSpread, 45)
        XCTAssertGreaterThan(chroma(listeningDark[center]), idleSpread + 40)

        // Working barge-in lifts cool-cyan (B and G) brightness on the bevel under Reduce Motion.
        let workingState = BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isWorking: true, reduceMotion: true, isDarkAppearance: true)
        let quietWork = BlossomAcousticEngine()
        var bargeInWork = BlossomAcousticEngine()
        bargeInWork.step(dt: 0.2, voiceLevel: 0.4, isVoiceActive: false, isWorking: true, reduceMotion: true)
        let workQuietPixels = try render(workingState, acoustics: quietWork)
        let workBargeInPixels = try render(workingState, acoustics: bargeInWork)
        XCTAssertGreaterThan(workBargeInPixels.reduce(0) { $0 + Int($1.y) }, workQuietPixels.reduce(0) { $0 + Int($1.y) })
        XCTAssertTrue(zip(workQuietPixels, workBargeInPixels).allSatisfy { a, b in
            a.w == b.w && a.x <= b.x && a.y <= b.y && a.z <= b.z
        })
    }

    private func outline(_ state: BlossomSurfaceState) -> [SIMD2<Double>] {
        let contour = BlossomContour(state: state)
        return (0..<360).map { contour.point(at: Double($0) * .pi / 180) }
    }

    func testSixRoundedPetalsAndSixCreases() {
        let points = outline(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 64))
        let radii = points.map { simd_length($0) }
        let sine = sin(Double.pi / 3)
        var peaks = 0
        var valleys = 0
        for i in points.indices {
            let p = points[i]
            let rotated = SIMD2(0.5 * p.x - sine * p.y, sine * p.x + 0.5 * p.y)
            XCTAssertLessThan(simd_distance(rotated, points[(i + 60) % points.count]), 1e-8)
            let before = radii[(i + radii.count - 1) % radii.count]
            let after = radii[(i + 1) % radii.count]
            if before < radii[i] && radii[i] >= after { peaks += 1 }
            if before > radii[i] && radii[i] <= after { valleys += 1 }
        }
        XCTAssertEqual(peaks, 6)
        XCTAssertEqual(valleys, 6)
        XCTAssertEqual(radii.max()!, 32, accuracy: 0.02)
        XCTAssertEqual(radii.min()! / radii.max()!, 0.84, accuracy: 0.005)
    }

    func testCapsuleMorphKeepsPositiveWindingAndContinuousPositions() {
        var state = BlossomSurfaceState(capsuleSize: CGSize(width: 360, height: 48), blossomDiameter: 64)
        var previous = outline(state)
        for p in previous {
            let spine = SIMD2(min(156, max(-156, p.x)), 0)
            XCTAssertEqual(simd_distance(p, spine), 24, accuracy: 1e-8)
        }

        // All rings are positive scalings of these rays. Check the signed fan area
        // including the closing seam, and bound vertex travel per progress step.
        for step in 0...256 {
            state.blossomProgress = CGFloat(step) / 256
            let points = outline(state)
            for i in points.indices {
                let a = points[i]
                let b = points[(i + 1) % points.count]
                guard a.x * b.y - a.y * b.x > 0, simd_distance(a, previous[i]) < 4 else {
                    return XCTFail("Fold or discontinuity at step \(step), vertex \(i)")
                }
            }
            previous = points
        }
    }

    func testEveryIndexedTriangleFacesForwardEvenAtTheSeamAndInTheAASkirt() {
        let indices = BlossomContour.indices.map(Int.init)
        for size in [CGSize(width: 400, height: 34), CGSize(width: 36, height: 120)] {
            for step in 0...32 {
                let state = BlossomSurfaceState(blossomProgress: CGFloat(step) / 32, capsuleSize: size)
                let outline = BlossomContour(state: state).outline()
                let vertices = [SIMD2<Float>.zero] + BlossomContour.rings.flatMap { radius in
                    outline.map { SIMD2($0.x, $0.y) * radius }
                }
                for i in stride(from: 0, to: indices.count, by: 3) {
                    let origin = vertices[indices[i]]
                    let u = vertices[indices[i + 1]] - origin
                    let v = vertices[indices[i + 2]] - origin
                    guard u.x * v.y - u.y * v.x > 0 else {
                        return XCTFail("Invalid winding in triangle \(i / 3) at progress \(state.blossomProgress)")
                    }
                }
            }
        }
    }

    func testDistinctEnvelopeAttackAndReleaseTimes() {
        var engine = BlossomAcousticEngine()
        engine.step(dt: 0.030, voiceLevel: 1, isVoiceActive: true, isWorking: false)
        XCTAssertEqual(engine.outerRimEnergy, 0.632, accuracy: 0.02)
        XCTAssertEqual(engine.specularEnergy, 0.699, accuracy: 0.02)
        XCTAssertEqual(engine.interiorSwirlEnergy, 0.313, accuracy: 0.02)
        let peak = engine
        engine.step(dt: 0.130, voiceLevel: 0, isVoiceActive: false, isWorking: false)
        XCTAssertEqual(engine.outerRimEnergy / peak.outerRimEnergy, 0.368, accuracy: 0.02)
        XCTAssertEqual(engine.specularEnergy / peak.specularEnergy, 0.554, accuracy: 0.02)
        XCTAssertEqual(engine.interiorSwirlEnergy / peak.interiorSwirlEnergy, 0.682, accuracy: 0.02)
    }

    func testEnvelopesAndPhaseAreIndependentOfFrameRate() {
        func samples(at fps: Int) -> [BlossomAcousticEngine] {
            var engine = BlossomAcousticEngine()
            let levels: [Float] = [0.8, 0, 0.2, 0]
            return levels.map { level in
                for _ in 0..<(fps / 2) {
                    let phase = engine.integratedPhase
                    engine.step(dt: 1 / Double(fps), voiceLevel: level, isVoiceActive: level > 0, isWorking: false)
                    XCTAssertGreaterThanOrEqual(engine.integratedPhase, phase)
                }
                return engine
            }
        }

        let reference = samples(at: 120)
        for fps in [8, 30, 60] {
            for (a, b) in zip(reference, samples(at: fps)) {
                XCTAssertEqual(a.outerRimEnergy, b.outerRimEnergy, accuracy: 1e-9)
                XCTAssertEqual(a.specularEnergy, b.specularEnergy, accuracy: 1e-9)
                XCTAssertEqual(a.interiorSwirlEnergy, b.interiorSwirlEnergy, accuracy: 1e-9)
                XCTAssertEqual(a.integratedPhase, b.integratedPhase, accuracy: 1e-9)
            }
        }
    }

    func testSpeechAcceleratesPhaseWithoutJumpAtSilence() {
        var engine = BlossomAcousticEngine()
        engine.step(dt: 0.001, voiceLevel: 0, isVoiceActive: false, isWorking: false)
        let quietStep = engine.integratedPhase
        engine.step(dt: 0.5, voiceLevel: 1, isVoiceActive: true, isWorking: false)
        let before = engine.integratedPhase
        engine.step(dt: 0.001, voiceLevel: 1, isVoiceActive: true, isWorking: false)
        let boundary = engine.integratedPhase
        let voicedStep = boundary - before
        XCTAssertGreaterThan(voicedStep, quietStep)
        engine.step(dt: 0.001, voiceLevel: 0, isVoiceActive: false, isWorking: false)
        XCTAssertEqual(engine.integratedPhase - boundary, voicedStep, accuracy: voicedStep * 0.01)
    }

    func testWorkingRespondsToQuietBargeInBeforeVoiceDetection() {
        var engine = BlossomAcousticEngine()
        engine.step(dt: 0.1, voiceLevel: 0, isVoiceActive: false, isWorking: true)
        XCTAssertEqual(engine.outerRimEnergy, 0)
        engine.step(dt: 0.1, voiceLevel: 0.01, isVoiceActive: false, isWorking: true)
        XCTAssertGreaterThan(engine.outerRimEnergy, 0)
        XCTAssertLessThan(engine.outerRimEnergy, 0.1)
        XCTAssertGreaterThan(engine.specularEnergy, 0)
        XCTAssertGreaterThan(engine.interiorSwirlEnergy, 0)
        engine.step(dt: 0.1, voiceLevel: 1, isVoiceActive: true, isWorking: true, isMuted: true)
        XCTAssertEqual(engine.outerRimEnergy + engine.specularEnergy + engine.interiorSwirlEnergy, 0)
    }

    func testHardwareNoiseFloorStaysZeroAndPausedAtZeroFPS() {
        var listeningEngine = BlossomAcousticEngine()
        var workingEngine = BlossomAcousticEngine()
        let noiseFloorSamples: [Float] = [0.001, 0.0015, 0.002, 0.0025, 0.003, 0.004]

        for sample in noiseFloorSamples {
            listeningEngine.step(dt: 1.0 / 60, voiceLevel: sample, isVoiceActive: true, isWorking: false)
            workingEngine.step(dt: 1.0 / 60, voiceLevel: sample, isVoiceActive: false, isWorking: true)

            XCTAssertEqual(listeningEngine.outerRimEnergy, 0)
            XCTAssertEqual(listeningEngine.specularEnergy, 0)
            XCTAssertEqual(listeningEngine.interiorSwirlEnergy, 0)
            XCTAssertEqual(workingEngine.outerRimEnergy, 0)
            XCTAssertEqual(workingEngine.specularEnergy, 0)
            XCTAssertEqual(workingEngine.interiorSwirlEnergy, 0)

            let quietListening = BlossomSurfaceState(voiceLevel: sample, isVoiceActive: true)
            XCTAssertEqual(BlossomFrameCadence.resolve(state: quietListening, acoustics: listeningEngine), .paused)
        }

        // Far-field speech just above the 0.004 deadband wakes both listening and working barge-in.
        let farField = BlossomSurfaceState(voiceLevel: 0.008, isVoiceActive: true)
        listeningEngine.step(dt: 0.05, voiceLevel: 0.008, isVoiceActive: true, isWorking: false)
        workingEngine.step(dt: 0.05, voiceLevel: 0.008, isVoiceActive: false, isWorking: true)
        XCTAssertGreaterThan(listeningEngine.outerRimEnergy, 0)
        XCTAssertGreaterThan(workingEngine.outerRimEnergy, 0)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: farField, acoustics: listeningEngine), .active)
    }

    func testReduceMotionFreezesExistingPhaseButKeepsMicResponse() {
        var engine = BlossomAcousticEngine()
        engine.step(dt: 0.25, voiceLevel: 0.1, isVoiceActive: true, isWorking: true)
        let initial = engine
        XCTAssertGreaterThan(initial.integratedPhase, 0)
        engine.step(dt: 2, voiceLevel: 1, isVoiceActive: true, isWorking: true, reduceMotion: true)
        XCTAssertEqual(engine.integratedPhase, initial.integratedPhase)
        XCTAssertGreaterThan(engine.specularEnergy, initial.specularEnergy)
    }

    func testCadencePausesSettledStatesAndPrioritizesInteraction() {
        typealias Cadence = BlossomFrameCadence
        let idle = BlossomSurfaceState()
        XCTAssertEqual(Cadence.resolve(state: idle), .paused)
        XCTAssertEqual(Cadence.resolve(state: .init(isVoiceActive: true)), .paused)
        XCTAssertEqual(Cadence.resolve(state: .init(isHovering: true, isPressed: true)), .paused)
        XCTAssertEqual(Cadence.resolve(state: .init(isWorking: true, isMuted: true)), .paused)
        XCTAssertEqual(Cadence.resolve(state: .init(isWorking: true, reduceMotion: true)), .paused)
        XCTAssertEqual(Cadence.resolve(state: .init(isWorking: true)), .active)
        XCTAssertEqual(Cadence.resolve(state: .init(voiceLevel: 0.1, isVoiceActive: true)), .active)
        XCTAssertEqual(Cadence.resolve(state: idle, isMorphing: true), .interactive)
        XCTAssertEqual(Cadence.resolve(state: idle, springActive: true), .interactive)
        let dormant = BlossomSurfaceState(isWorking: true, isDormant: true)
        XCTAssertEqual(Cadence.resolve(state: dormant, isMorphing: true, springActive: true), .paused)
    }

    func testReleaseTailEndsAtZeroFPS() {
        var engine = BlossomAcousticEngine()
        engine.step(dt: 0.5, voiceLevel: 1, isVoiceActive: true, isWorking: false)
        engine.step(dt: 1, voiceLevel: 0, isVoiceActive: false, isWorking: false)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: .init(), acoustics: engine), .tail)
        engine.step(dt: 5, voiceLevel: 0, isVoiceActive: false, isWorking: false)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: .init(), acoustics: engine), .paused)
    }

    func testMorphReversesContinuouslyAndHeldPressStopsTicking() {
        var motion = BlossomMotion(.init())
        motion.setTarget(.init(blossomProgress: 1, isPressed: true))
        XCTAssertEqual(motion.cadence, .interactive)
        motion.advance(by: 0.05)
        let midway = motion.presentation.blossomProgress
        XCTAssertGreaterThan(midway, 0)
        XCTAssertLessThan(midway, 1)
        motion.setTarget(.init(isPressed: true))
        XCTAssertEqual(motion.presentation.blossomProgress, midway)
        for _ in 0..<120 { motion.advance(by: 1.0 / 120) }
        XCTAssertEqual(motion.presentation.blossomProgress, 0)
        XCTAssertEqual(motion.press, 1)
        XCTAssertEqual(motion.cadence, .paused)

        // Crisp ~200ms mood transition settles cleanly to paused at 60fps, while Reduce Motion snaps immediately.
        motion.setTarget(.init(isVoiceActive: true, isPressed: true))
        XCTAssertEqual(motion.cadence, .active)
        motion.advance(by: 0.040)
        XCTAssertGreaterThan(motion.mood.listening, 0.55)
        XCTAssertLessThan(motion.mood.listening, 0.75)
        // 13 additional 60fps frames (~217ms) must settle completely to 1.0 and pause (<= ~260ms total, never ~967ms).
        for _ in 0..<13 { motion.advance(by: 1.0 / 60.0) }
        XCTAssertEqual(motion.mood.listening, 1)
        XCTAssertEqual(motion.cadence, .paused)

        // Dormant idle capsule keeps neutral glass mood (0, 0, 0) instead of forcing muted silver.
        let dormantIdleMood = BlossomMoodWeights(state: .init(blossomProgress: 0, isDormant: true))
        XCTAssertEqual(dormantIdleMood.listening, 0)
        XCTAssertEqual(dormantIdleMood.working, 0)
        XCTAssertEqual(dormantIdleMood.muted, 0)

        motion.setTarget(.init(blossomProgress: 1, isWorking: true, reduceMotion: true))
        XCTAssertEqual(motion.presentation.blossomProgress, 1)
        XCTAssertEqual(motion.mood.working, 1)
        XCTAssertEqual(motion.press, 0)
        XCTAssertEqual(motion.cadence, .paused)
    }

    func testFrameRateRanges() {
        XCTAssertEqual(BlossomFrameCadence.interactive.range.preferred, 120)
        XCTAssertEqual(BlossomFrameCadence.active.range.minimum, 30)
        XCTAssertEqual(BlossomFrameCadence.active.range.maximum, 60)
        XCTAssertEqual(BlossomFrameCadence.tail.range.preferred, 8)
    }

    @MainActor
    func testHostViewWindowMountDrawMuteSettleAndDeallocatesWithoutRetainCycle() {
        weak var weakHost: BlossomHostView?
        autoreleasepool {
            let window = NSWindow(
                contentRect: NSRect(x: -10000, y: -10000, width: 120, height: 120),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            let host = BlossomHostView(state: BlossomSurfaceState(
                blossomProgress: 1, blossomDiameter: 68, voiceLevel: 0.4, isVoiceActive: true
            ))
            weakHost = host
            host.frame = NSRect(x: 0, y: 0, width: 120, height: 120)
            window.contentView?.addSubview(host)
            host.layoutSubtreeIfNeeded()

            // Mounted in active speech -> CADisplayLink is live and draws frames.
            XCTAssertEqual(host.currentCadence, .active)
            XCTAssertFalse(host.isDisplayLinkPaused)
            host.drawFrame()
            XCTAssertGreaterThanOrEqual(host.drawnFrameCount, 1)

            // Noise-floor jitter during quiet listening never wakes the GPU after mute/quiet settle.
            host.update(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, voiceLevel: 0, isMuted: true))
            for _ in 0..<8 { host.stepForTesting(dt: 0.25) }
            XCTAssertEqual(host.currentCadence, .paused)
            XCTAssertTrue(host.isDisplayLinkPaused)

            let settledDraws = host.drawnFrameCount
            for noise in [Float(0.001), Float(0.002), Float(0.003)] {
                host.update(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, voiceLevel: noise, isMuted: true))
                XCTAssertEqual(host.drawnFrameCount, settledDraws)
                XCTAssertTrue(host.isDisplayLinkPaused)
            }

            // Re-activate right before unmount to prove tearing down an actively ticking display link leaks nothing.
            host.update(BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isWorking: true))
            XCTAssertFalse(host.isDisplayLinkPaused)
            host.removeFromSuperview()
            window.close()
        }
        XCTAssertNil(weakHost, "BlossomHostView must deallocate cleanly with zero CADisplayLink retain cycle")
    }
}
