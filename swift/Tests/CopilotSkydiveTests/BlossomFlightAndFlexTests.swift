import AppKit
import CoreGraphics
import Metal
import simd
import XCTest
@testable import CopilotSkydive

final class BlossomFlightAndFlexTests: XCTestCase {

    // MARK: - 1. Elastic Glass Shoulder Flex Geometry & Winding Guardrails

    func testExtremeElasticShoulderPullPreservesPositiveWindingAcrossCapsuleAndBlossom() {
        let indices = BlossomContour.indices.map(Int.init)
        let extremePullVectors: [SIMD2<Double>] = [
            SIMD2(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1),
            SIMD2(1, 1), SIMD2(-1, 1), SIMD2(1, -1), SIMD2(-1, -1),
            SIMD2(0.7, 0.3), SIMD2(-0.4, 0.9), SIMD2(0.25, -0.95),
        ]
        let extremePullAnchors: [SIMD2<Double>] = [
            SIMD2(0, 0), SIMD2(1, 0), SIMD2(-1, 0), SIMD2(0, 1), SIMD2(0, -1),
            SIMD2(1, 1), SIMD2(-1, 1), SIMD2(1, -1), SIMD2(-1, -1),
        ]
        let configurations: [(capsule: CGSize, diameter: CGFloat, progresses: [CGFloat])] = [
            (CGSize(width: 248, height: 44), 68, [0.0, 0.35, 0.7, 1.0]),
            (CGSize(width: 384, height: 96), 68, [0.0, 0.5, 1.0]),
            (CGSize(width: 400, height: 34), 64, [0.0, 0.5, 1.0]),
            (CGSize(width: 36, height: 120), 64, [0.0, 0.5, 1.0]),
        ]

        for cfg in configurations {
            for progress in cfg.progresses {
                for anchor in extremePullAnchors {
                    for pull in extremePullVectors {
                        let flex = BlossomFlexState(pullPoint: anchor, pullDisplacement: pull)
                        let state = BlossomSurfaceState(
                            blossomProgress: progress,
                            capsuleSize: cfg.capsule,
                            blossomDiameter: cfg.diameter,
                            flex: flex
                        )
                        let contour = BlossomContour(state: state)
                        let outline = contour.outline()
                        let bounds = contour.boundingHalfExtents(for: outline)
                        let vertices = [SIMD2<Float>.zero] + BlossomContour.rings.flatMap { r in
                            outline.map { SIMD2($0.x, $0.y) * r }
                        }

                        for v in outline {
                            XCTAssertTrue(v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite)
                            XCTAssertLessThanOrEqual(Double(abs(v.x)), bounds.x + 1e-4)
                            XCTAssertLessThanOrEqual(Double(abs(v.y)), bounds.y + 1e-4)
                        }

                        for i in stride(from: 0, to: indices.count, by: 3) {
                            let origin = vertices[indices[i]]
                            let u = vertices[indices[i + 1]] - origin
                            let v = vertices[indices[i + 2]] - origin
                            let det = u.x * v.y - u.y * v.x
                            guard det > 0 else {
                                return XCTFail(
                                    "Flipped or degenerate triangle \(i / 3) (det=\(det)) for capsule=\(cfg.capsule), progress=\(progress), anchor=\(anchor), pull=\(pull)"
                                )
                            }
                        }
                    }
                }
            }
        }
    }

    func testLocalizedShoulderPullStretchesPulledSideAndRespectsReduceMotion() {
        let baseState = BlossomSurfaceState(
            blossomProgress: 0,
            capsuleSize: CGSize(width: 248, height: 44),
            blossomDiameter: 68
        )
        let pulledRightState = BlossomSurfaceState(
            blossomProgress: 0,
            capsuleSize: CGSize(width: 248, height: 44),
            blossomDiameter: 68,
            flex: BlossomFlexState(pullPoint: SIMD2(1, 0), pullDisplacement: SIMD2(1, 0))
        )
        let reducedPulledState = BlossomSurfaceState(
            blossomProgress: 0,
            capsuleSize: CGSize(width: 248, height: 44),
            blossomDiameter: 68,
            reduceMotion: true,
            flex: BlossomFlexState(pullPoint: SIMD2(1, 0), pullDisplacement: SIMD2(1, 0))
        )

        let baseContour = BlossomContour(state: baseState)
        let pulledContour = BlossomContour(state: pulledRightState)
        let reducedContour = BlossomContour(state: reducedPulledState)

        let baseRight = baseContour.point(at: 0)
        let baseLeft = baseContour.point(at: .pi)
        let pulledRight = pulledContour.point(at: 0)
        let pulledLeft = pulledContour.point(at: .pi)

        XCTAssertGreaterThan(pulledRight.x, baseRight.x + 8.0, "Pulled right shoulder must stretch outward visibly")
        XCTAssertGreaterThan(abs(pulledRight.x - baseRight.x), abs(pulledLeft.x - baseLeft.x) * 1.5,
                             "Localized stretch must dominate the pulled side over the opposite side")
        XCTAssertEqual(reducedPulledState.flex, .zero, "Reduce Motion must clamp flex strictly to .zero")
        XCTAssertEqual(reducedContour.outline(), baseContour.outline(), "Reduce Motion must leave contour geometry completely fixed")
    }

    @MainActor
    func testElasticFlexMetalRenderNeverClipsEdgesEvenInCompactViewport() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }
        let renderer = try XCTUnwrap(BlossomMetalRenderer(device: device))

        @MainActor
        func renderOffscreen(width: Int, height: Int, state: BlossomSurfaceState) throws -> [SIMD4<UInt8>] {
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            descriptor.storageMode = .shared
            descriptor.usage = .renderTarget
            let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
            let buffer = try XCTUnwrap(renderer.queue.makeCommandBuffer())
            renderer.encode(
                into: buffer,
                texture: texture,
                size: CGSize(width: width, height: height),
                state: state,
                acoustics: BlossomAcousticEngine(),
                press: 0
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: width * height)
            texture.getBytes(
                &pixels,
                bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
            return pixels
        }

        // Tight 68x68 viewport for 68pt Blossom under extreme diagonal pull (1, 1) must stay 100% unclipped.
        let neutralBlossom = BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isVoiceActive: true)
        let extremePulledBlossom = BlossomSurfaceState(
            blossomProgress: 1,
            blossomDiameter: 68,
            isVoiceActive: true,
            flex: BlossomFlexState(pullPoint: SIMD2(1, 1), pullDisplacement: SIMD2(1, 1))
        )
        let neutralPixels = try renderOffscreen(width: 68, height: 68, state: neutralBlossom)
        let pulledPixels = try renderOffscreen(width: 68, height: 68, state: extremePulledBlossom)

        XCTAssertNotEqual(neutralPixels, pulledPixels, "Deformed shoulder must visibly alter rendered pixels and specular normals")
        for x in 0..<68 {
            XCTAssertEqual(pulledPixels[x].w, 0, "Top edge clipped at x=\(x)")
            XCTAssertEqual(pulledPixels[67 * 68 + x].w, 0, "Bottom edge clipped at x=\(x)")
        }
        for y in 0..<68 {
            XCTAssertEqual(pulledPixels[y * 68].w, 0, "Left edge clipped at y=\(y)")
            XCTAssertEqual(pulledPixels[y * 68 + 67].w, 0, "Right edge clipped at y=\(y)")
        }
        XCTAssertTrue(pulledPixels.allSatisfy { max($0.x, $0.y, $0.z) <= $0.w })

        // Compact 272x68 capsule viewport under extreme diagonal pull (-1, 1) must also never clip.
        let pulledCapsule = BlossomSurfaceState(
            blossomProgress: 0,
            capsuleSize: CGSize(width: 248, height: 44),
            blossomDiameter: 68,
            isDarkAppearance: true,
            flex: BlossomFlexState(pullPoint: SIMD2(-1, 1), pullDisplacement: SIMD2(-1, 1))
        )
        let capsulePixels = try renderOffscreen(width: 272, height: 68, state: pulledCapsule)
        for x in 0..<272 {
            XCTAssertEqual(capsulePixels[x].w, 0, "Capsule top edge clipped at x=\(x)")
            XCTAssertEqual(capsulePixels[67 * 272 + x].w, 0, "Capsule bottom edge clipped at x=\(x)")
        }
        for y in 0..<68 {
            XCTAssertEqual(capsulePixels[y * 272].w, 0, "Capsule left edge clipped at y=\(y)")
            XCTAssertEqual(capsulePixels[y * 272 + 271].w, 0, "Capsule right edge clipped at y=\(y)")
        }
    }

    // MARK: - 2. Elastic Flex Spring Physics & Strictly 0 FPS Settle

    func testBlossomFlexSpringIsFrameRateIndependentRecoilsAndSettlesToZeroFPS() {
        let pulledTarget = BlossomFlexState(pullPoint: SIMD2(0.8, 0.4), pullDisplacement: SIMD2(0.75, -0.35))

        func simulate(fps: Int) -> (pulled: BlossomFlexSpring, midRecoil: BlossomFlexSpring, settled: BlossomFlexSpring, minOvershootX: Double) {
            var spring = BlossomFlexSpring()
            let dt = 1.0 / Double(fps)
            // Pull phase: exact 0.20s (24 steps @ 120Hz, 12 @ 60Hz, 6 @ 30Hz)
            for _ in 0..<(fps / 5) {
                spring.advance(to: pulledTarget, dt: dt)
            }
            let pulled = spring

            // Release recoil phase: exact 0.10s midpoint and 0.60s total
            var minOvershootX = Double.greatestFiniteMagnitude
            var midRecoil = spring
            let totalSteps = (fps * 3) / 5
            let midStep = fps / 10
            for step in 1...totalSteps {
                spring.advance(to: .zero, dt: dt)
                minOvershootX = min(minOvershootX, spring.displacement.x)
                if step == midStep {
                    midRecoil = spring
                }
            }
            return (pulled, midRecoil, spring, minOvershootX)
        }

        let ref = simulate(fps: 120)
        // Must exhibit genuine underdamped PillBounce recoil past zero on release before settling cleanly.
        XCTAssertLessThan(ref.minOvershootX, -0.01, "Release must produce subtle elastic underdamped recoil past 0")
        XCTAssertEqual(ref.settled.state, .zero)
        XCTAssertTrue(ref.settled.isAtRest)

        for fps in [60, 30] {
            let cmp = simulate(fps: fps)
            XCTAssertEqual(cmp.pulled.displacement.x, ref.pulled.displacement.x, accuracy: 1e-6)
            XCTAssertEqual(cmp.pulled.displacement.y, ref.pulled.displacement.y, accuracy: 1e-6)
            XCTAssertEqual(cmp.midRecoil.displacement.x, ref.midRecoil.displacement.x, accuracy: 1e-6)
            XCTAssertEqual(cmp.midRecoil.displacement.y, ref.midRecoil.displacement.y, accuracy: 1e-6)
            XCTAssertEqual(cmp.settled.state, .zero)
            XCTAssertTrue(cmp.settled.isAtRest)
        }

        // Verify BlossomMotion wakes to .interactive during pull/recoil and strictly settles to .paused (0 FPS) even in Muted & Idle.
        for base in [
            BlossomSurfaceState(blossomProgress: 0, isDormant: false),
            BlossomSurfaceState(blossomProgress: 1, isVoiceActive: true, isMuted: true),
            BlossomSurfaceState(blossomProgress: 1, voiceLevel: 0.002, isVoiceActive: true),
        ] {
            var motion = BlossomMotion(base)
            XCTAssertEqual(motion.cadence, .paused)

            var pulled = base
            pulled.flex = pulledTarget
            motion.setTarget(pulled)
            XCTAssertEqual(motion.cadence, .interactive)
            for _ in 0..<15 { motion.advance(by: 1.0 / 120.0) }
            XCTAssertFalse(motion.presentation.flex.isZero)

            motion.setTarget(base)
            XCTAssertEqual(motion.cadence, .interactive, "Recoil must remain interactive until settled")
            for _ in 0..<72 { motion.advance(by: 1.0 / 120.0) }
            XCTAssertEqual(motion.presentation.flex, .zero)
            XCTAssertEqual(motion.cadence, .paused, "Settled flex must return strictly to 0 FPS (.paused)")
        }

        // Reduce Motion disables elastic flex immediately and keeps 0 FPS.
        let reduced = BlossomSurfaceState(
            blossomProgress: 1, isVoiceActive: true, reduceMotion: true, flex: pulledTarget
        )
        var reducedMotion = BlossomMotion(reduced)
        XCTAssertEqual(reducedMotion.presentation.flex, .zero)
        XCTAssertEqual(reducedMotion.cadence, .paused)
        reducedMotion.advance(by: 0.05)
        XCTAssertEqual(reducedMotion.presentation.flex, .zero)
        XCTAssertEqual(reducedMotion.cadence, .paused)
    }

    func testComposerBlossomStateBuilderFlexAndReduceMotionContract() {
        let flex = BlossomFlexState(pullPoint: SIMD2(0.5, 0.2), pullDisplacement: SIMD2(0.4, -0.2))
        let capsuleSize = CGSize(width: 248, height: 44)

        let activeIdleFlex = ComposerBlossomStateBuilder.resolve(
            mode: .idleCapsule, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: true, capsuleSize: capsuleSize,
            voiceLevel: 0, reduceMotion: false, isDarkAppearance: false, flex: flex
        )
        XCTAssertFalse(activeIdleFlex.isDormant)
        XCTAssertEqual(activeIdleFlex.flex, flex)

        let reducedIdleFlex = ComposerBlossomStateBuilder.resolve(
            mode: .idleCapsule, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: true, capsuleSize: capsuleSize,
            voiceLevel: 0, reduceMotion: true, isDarkAppearance: false, flex: flex
        )
        XCTAssertTrue(reducedIdleFlex.isDormant)
        XCTAssertEqual(reducedIdleFlex.flex, .zero)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: reducedIdleFlex), .paused)

        let hiddenFlex = ComposerBlossomStateBuilder.resolve(
            mode: .listeningBlossom, isMuted: false, isHovering: false, isPressed: false,
            isVoiceDormant: false, isCapsuleDormant: false, isPanelHidden: true,
            capsuleSize: capsuleSize, voiceLevel: 0.4, reduceMotion: false, isDarkAppearance: false, flex: flex
        )
        XCTAssertTrue(hiddenFlex.isDormant)
        XCTAssertEqual(hiddenFlex.flex, .zero)
        XCTAssertEqual(BlossomFrameCadence.resolve(state: hiddenFlex), .paused)
    }

    // MARK: - 3. 21-Tap Directional GPU Motion Blur Shutter (`dockShutter`) Metal Tests

    @MainActor
    func testDockShutterMetalShaderCompilesCachesAndVerifiesIdentityBlurAndCenterLuminance() throws {
        guard let device = MTLCreateSystemDefaultDevice() else {
            throw XCTSkip("Metal device unavailable")
        }

        let library = try device.makeLibrary(source: BlossomMetalRenderer.shutterShaderSource, options: nil)
        XCTAssertNotNil(library.makeFunction(name: "dockShutterVertex"))
        XCTAssertNotNil(library.makeFunction(name: "dockShutterFragment"))

        let first = try XCTUnwrap(BlossomMetalRenderer(device: device))
        let second = try XCTUnwrap(BlossomMetalRenderer(device: device))
        XCTAssertEqual(
            ObjectIdentifier(first.shutterPipeline as AnyObject),
            ObjectIdentifier(second.shutterPipeline as AnyObject),
            "dockShutter pipeline must be cached across renderer instances"
        )

        // Build deterministic synthetic 128x128 BGRA8 source texture: crisp white crystal disc (r=10px) at center.
        let size = 128
        let cx = size / 2
        let cy = size / 2
        var sourcePixels = [SIMD4<UInt8>](repeating: .zero, count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let dx = Double(x - cx)
                let dy = Double(y - cy)
                let dist = hypot(dx, dy)
                if dist <= 10.0 {
                    // Bright crisp crystal core at center (255), soft luminous halo (160) around it.
                    let intensity: UInt8 = dist <= 3.0 ? 255 : 160
                    sourcePixels[y * size + x] = SIMD4(intensity, intensity, intensity, 255)
                }
            }
        }

        let srcDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        srcDesc.storageMode = .shared
        srcDesc.usage = [.shaderRead]
        let sourceTex = try XCTUnwrap(device.makeTexture(descriptor: srcDesc))
        sourceTex.replace(
            region: MTLRegionMake2D(0, 0, size, size),
            mipmapLevel: 0,
            withBytes: sourcePixels,
            bytesPerRow: size * 4
        )

        let dstDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: size, height: size, mipmapped: false
        )
        dstDesc.storageMode = .shared
        dstDesc.usage = [.renderTarget]
        let destTex = try XCTUnwrap(device.makeTexture(descriptor: dstDesc))

        @MainActor
        func runShutter(_ shutter: SIMD2<Float>, opacity: Float = 1.0) throws -> [SIMD4<UInt8>] {
            let buffer = try XCTUnwrap(first.queue.makeCommandBuffer())
            first.encodeShutterPass(
                into: buffer,
                source: sourceTex,
                destination: destTex,
                shutter: shutter,
                opacity: opacity
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            var out = [SIMD4<UInt8>](repeating: .zero, count: size * size)
            destTex.getBytes(&out, bytesPerRow: size * 4, from: MTLRegionMake2D(0, 0, size, size), mipmapLevel: 0)
            return out
        }

        // 1. Zero shutter == exact pixel-for-pixel identity.
        let identity = try runShutter(.zero)
        XCTAssertEqual(identity, sourcePixels, "Zero shutter must be exact identity copy")

        // 2. Vertical velocity shutter (0, 0.22): streaks vertically only, preserves >=12.5% center luminance & transparent corners.
        let verticalBlur = try runShutter(SIMD2(0, 0.22))
        XCTAssertEqual(verticalBlur[0], .zero)
        XCTAssertEqual(verticalBlur[size - 1], .zero)
        XCTAssertEqual(verticalBlur[(size - 1) * size], .zero)
        XCTAssertEqual(verticalBlur[size * size - 1], .zero)
        XCTAssertTrue(verticalBlur.allSatisfy { max($0.x, $0.y, $0.z) <= $0.w }, "Premultiplied alpha must hold")

        // Points along the vertical shutter axis outside the r=10 disc (cy ± 18) must streak non-zero.
        XCTAssertGreaterThan(verticalBlur[(cy - 18) * size + cx].w, 20, "Vertical shutter must streak upward")
        XCTAssertGreaterThan(verticalBlur[(cy + 18) * size + cx].w, 20, "Vertical shutter must streak downward")
        // Points perpendicular to vertical shutter axis (cx ± 18) must remain completely transparent.
        XCTAssertEqual(verticalBlur[cy * size + (cx - 18)], .zero, "Vertical shutter must not smear horizontally")
        XCTAssertEqual(verticalBlur[cy * size + (cx + 18)], .zero, "Vertical shutter must not smear horizontally")

        // Crisp 12.5% center highlight retention: center brightness must strictly exceed pure blurred-only neighbor energy.
        let centerPixel = verticalBlur[cy * size + cx]
        let offCorePixel = verticalBlur[(cy + 6) * size + cx]
        XCTAssertGreaterThan(centerPixel.x, offCorePixel.x + 15, "12.5% crisp center blend must keep core crystal highlight luminous")
        XCTAssertGreaterThanOrEqual(centerPixel.x, 32, "Center luminance must preserve at least 12.5% of crisp center (255 * 0.125 ≈ 32)")

        // 3. Horizontal velocity shutter (0.22, 0): streaks horizontally only.
        let horizontalBlur = try runShutter(SIMD2(0.22, 0))
        XCTAssertGreaterThan(horizontalBlur[cy * size + (cx - 18)].w, 20, "Horizontal shutter must streak left")
        XCTAssertGreaterThan(horizontalBlur[cy * size + (cx + 18)].w, 20, "Horizontal shutter must streak right")
        XCTAssertEqual(horizontalBlur[(cy - 18) * size + cx], .zero, "Horizontal shutter must not smear vertically")
        XCTAssertEqual(horizontalBlur[(cy + 18) * size + cx], .zero, "Horizontal shutter must not smear vertically")

        // 4. Full two-pass encodeWithShutter rendering real 6-petal Blossom into shared destination texture,
        //    plus verifying single-pass stationary bypass preserves partial opacity < 1.0.
        let carrierSize = 160
        let blossomDestDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: carrierSize, height: carrierSize, mipmapped: false
        )
        blossomDestDesc.storageMode = .shared
        blossomDestDesc.usage = [.renderTarget]
        let blossomDest = try XCTUnwrap(device.makeTexture(descriptor: blossomDestDesc))
        let blossomState = BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isVoiceActive: true)

        @MainActor
        func renderBlossomShutter(_ shutter: SIMD2<Float>, opacity: Float = 1.0) throws -> [SIMD4<UInt8>] {
            let buffer = try XCTUnwrap(first.queue.makeCommandBuffer())
            first.encodeWithShutter(
                into: buffer,
                texture: blossomDest,
                size: CGSize(width: carrierSize, height: carrierSize),
                state: blossomState,
                acoustics: BlossomAcousticEngine(),
                press: 0,
                shutter: shutter,
                opacity: opacity
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            XCTAssertEqual(buffer.status, .completed)
            var pixels = [SIMD4<UInt8>](repeating: .zero, count: carrierSize * carrierSize)
            blossomDest.getBytes(&pixels, bytesPerRow: carrierSize * 4, from: MTLRegionMake2D(0, 0, carrierSize, carrierSize), mipmapLevel: 0)
            return pixels
        }

        let staticBlossom = try renderBlossomShutter(.zero, opacity: 1.0)
        let halfOpacityStatic = try renderBlossomShutter(.zero, opacity: 0.5)
        let centerIdx = (carrierSize / 2) * carrierSize + (carrierSize / 2)
        XCTAssertGreaterThan(staticBlossom[centerIdx].w, 220)
        XCTAssertLessThan(halfOpacityStatic[centerIdx].w, staticBlossom[centerIdx].w / 2 + 8)
        XCTAssertGreaterThan(halfOpacityStatic[centerIdx].w, staticBlossom[centerIdx].w / 2 - 8)
        XCTAssertTrue(halfOpacityStatic.allSatisfy { max($0.x, $0.y, $0.z) <= $0.w })

        let streakedBlossom = try renderBlossomShutter(SIMD2(0, 0.16), opacity: 1.0)
        XCTAssertEqual(streakedBlossom[0], .zero)
        XCTAssertEqual(streakedBlossom[carrierSize - 1], .zero)
        XCTAssertEqual(streakedBlossom[(carrierSize - 1) * carrierSize], .zero)
        XCTAssertEqual(streakedBlossom[carrierSize * carrierSize - 1], .zero)
        XCTAssertTrue(streakedBlossom.allSatisfy { max($0.x, $0.y, $0.z) <= $0.w })

        // Streaked Blossom covers more vertical rows along center column while keeping horizontal span identical.
        let midCol = carrierSize / 2
        let staticVertSpan = (0..<carrierSize).filter { staticBlossom[$0 * carrierSize + midCol].w > 10 }.count
        let streakedVertSpan = (0..<carrierSize).filter { streakedBlossom[$0 * carrierSize + midCol].w > 10 }.count
        XCTAssertGreaterThan(streakedVertSpan, staticVertSpan + 20, "Vertical shutter must elongate flying Blossom vertically")

        first.releaseOffscreenResources()
    }

    // MARK: - 4. ComposerFlightTrajectory Public-API Dock Resolution & Kinematics

    func testDockPlacementHeuristicsAcrossBottomLeftRightAndMultiMonitorScreens() {
        // Bottom visible Dock (standard macOS 1512x982)
        let bottomFrame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let bottomVisible = CGRect(x: 0, y: 72, width: 1512, height: 874)
        XCTAssertEqual(ComposerFlightTrajectory.resolveDockEdge(frame: bottomFrame, visibleFrame: bottomVisible), .bottom)
        let bottomAnchor = ComposerFlightTrajectory.resolveDockAnchor(frame: bottomFrame, visibleFrame: bottomVisible)
        XCTAssertEqual(bottomAnchor.x, 756, accuracy: 0.5)
        XCTAssertEqual(bottomAnchor.y, 36, accuracy: 0.5)

        // Bottom auto-hidden Dock (zero bottom inset)
        let autoHideVisible = CGRect(x: 0, y: 0, width: 1512, height: 944)
        XCTAssertEqual(ComposerFlightTrajectory.resolveDockEdge(frame: bottomFrame, visibleFrame: autoHideVisible), .bottom)
        let autoHideAnchor = ComposerFlightTrajectory.resolveDockAnchor(frame: bottomFrame, visibleFrame: autoHideVisible)
        XCTAssertEqual(autoHideAnchor.x, 756, accuracy: 0.5)
        XCTAssertEqual(autoHideAnchor.y, ComposerFlightTrajectory.minDockMarginPoints, accuracy: 0.5)

        // Left Dock
        let leftFrame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
        let leftVisible = CGRect(x: 68, y: 0, width: 1852, height: 1044)
        XCTAssertEqual(ComposerFlightTrajectory.resolveDockEdge(frame: leftFrame, visibleFrame: leftVisible), .left)
        let leftAnchor = ComposerFlightTrajectory.resolveDockAnchor(frame: leftFrame, visibleFrame: leftVisible)
        XCTAssertEqual(leftAnchor.x, 34, accuracy: 0.5)
        XCTAssertEqual(leftAnchor.y, leftVisible.midY, accuracy: 0.5)

        // Right Dock on secondary monitor with non-zero origin
        let rightFrame = CGRect(x: 1512, y: -200, width: 2560, height: 1440)
        let rightVisible = CGRect(x: 1512, y: -200, width: 2484, height: 1404)
        XCTAssertEqual(ComposerFlightTrajectory.resolveDockEdge(frame: rightFrame, visibleFrame: rightVisible), .right)
        let rightAnchor = ComposerFlightTrajectory.resolveDockAnchor(frame: rightFrame, visibleFrame: rightVisible)
        XCTAssertEqual(rightAnchor.x, rightFrame.maxX - 38, accuracy: 0.5)
        XCTAssertEqual(rightAnchor.y, rightVisible.midY, accuracy: 0.5)
    }

    func testFlightTrajectoryZeroJerkEndpointsDirectionalShutterAndBoundsClamp() {
        let frame = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let visible = CGRect(x: 0, y: 72, width: 1512, height: 874)
        let topCenter = CGPoint(x: 756, y: 912)
        let carrierSize = ComposerFlightTrajectory.carrierSize(
            capsuleSize: CGSize(width: 248, height: 44),
            blossomDiameter: 68
        )

        let toDock = ComposerFlightTrajectory.make(
            direction: .toDock,
            composerCenter: topCenter,
            screenFrame: frame,
            visibleFrame: visible,
            startBlossomProgress: 0.0,
            endBlossomProgress: 1.0
        )

        let start = toDock.sample(at: 0, carrierSize: carrierSize)
        let mid = toDock.sample(at: toDock.duration * 0.5, carrierSize: carrierSize)
        let end = toDock.sample(at: toDock.duration, carrierSize: carrierSize)

        XCTAssertEqual(start.center.x, topCenter.x, accuracy: 1e-4)
        XCTAssertEqual(start.center.y, topCenter.y, accuracy: 1e-4)
        XCTAssertEqual(start.shutterUV, .zero)
        XCTAssertFalse(start.isComplete)

        // Downward flight in AppKit has velocity.dy < 0 -> Metal UV (+v down) has shutterUV.y > 0.
        XCTAssertLessThan(mid.velocity.dy, -1000)
        XCTAssertGreaterThan(mid.shutterUV.y, 0.05)
        XCTAssertEqual(mid.shutterUV.x, 0, accuracy: 1e-5)
        XCTAssertEqual(mid.blossomProgress, 1.0, accuracy: 1e-4, "Capsule condenses into 6-petal Blossom before mid-flight")

        XCTAssertTrue(end.isComplete)
        XCTAssertEqual(end.shutterUV, .zero, "Arrival must bypass blur cleanly")
        XCTAssertEqual(end.opacity, 0.0, accuracy: 1e-4)
        XCTAssertEqual(end.center.y, 36, accuracy: 0.5)

        // Reveal flight reverses direction (velocity.dy > 0 -> Metal shutterUV.y < 0) and lands at scale 1.0, opacity 1.0.
        let fromDock = ComposerFlightTrajectory.make(
            direction: .fromDock,
            composerCenter: topCenter,
            screenFrame: frame,
            visibleFrame: visible,
            startBlossomProgress: 1.0,
            endBlossomProgress: 0.0
        )
        let revealMid = fromDock.sample(at: fromDock.duration * 0.5, carrierSize: carrierSize)
        let revealEnd = fromDock.sample(at: fromDock.duration, carrierSize: carrierSize)
        XCTAssertGreaterThan(revealMid.velocity.dy, 1000)
        XCTAssertLessThan(revealMid.shutterUV.y, -0.05)
        XCTAssertTrue(revealEnd.isComplete)
        XCTAssertEqual(revealEnd.shutterUV, .zero)
        XCTAssertEqual(revealEnd.scale, 1.0, accuracy: 1e-4)
        XCTAssertEqual(revealEnd.opacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(revealEnd.blossomProgress, 0.0, accuracy: 1e-4)

        // Huge 4K distance must clamp shutterUV strictly inside safe carrier headroom (<= 0.25 UV).
        let huge = ComposerFlightTrajectory.make(
            direction: .toDock,
            composerCenter: CGPoint(x: 2000, y: 3900),
            screenFrame: CGRect(x: 0, y: 0, width: 4000, height: 4000),
            visibleFrame: CGRect(x: 0, y: 80, width: 4000, height: 3880)
        )
        let hugeMid = huge.sample(at: huge.duration * 0.5, carrierSize: carrierSize)
        XCTAssertLessThanOrEqual(Double(simd_length(hugeMid.shutterUV)), 0.25)
    }

    // MARK: - 5. ComposerFlightController & ComposerPanelController Lifecycle, Reversal & Reduce Motion

    @MainActor
    func testFlightMidAirReversalCancellationReduceMotionAndZeroFPSTeardown() throws {
        _ = NSApplication.shared
        let suiteName = "skydive.flight.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        controller.reduceMotionProvider = { false }
        let flight = controller.flightControllerForTesting

        // Initial cold show() places panel immediately at full opacity without triggering Dock flight.
        controller.show()
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 1.0, accuracy: 1e-4)
        XCTAssertFalse(flight.isFlying)
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting)

        // 1. Hide triggers .toDock flight while ordering out Composer panel immediately.
        controller.hide()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertTrue(flight.isFlying)
        XCTAssertEqual(flight.activeDirection, .toDock)
        let genAfterHide = flight.flightGeneration

        // Step deterministically to mid-flight (0.13s).
        let midHideSample = try XCTUnwrap(flight.stepFlightForTesting(elapsed: 0.13))
        XCTAssertFalse(midHideSample.isComplete)
        let midAirCenter = midHideSample.center
        let midAirVelocity = midHideSample.velocity
        XCTAssertLessThan(midAirVelocity.dy, -100, "Downward hide flight must carry negative Y velocity at midpoint")
        let hideDisplayLinkCreations = flight.displayLinkCreationCountForTesting

        // 2. Rapid Hide -> Show reversal mid-flight increments monotonic flightGeneration, recreates a fresh
        //    screen-bound DisplayLink, preserves first-order velocity, reverses from live mid-air center,
        //    and keeps the backing main panel hidden & non-interactive (zero dual Metal rendering!).
        controller.show()
        XCTAssertTrue(controller.isPanelVisible, "Logical visibility must report true while revealing from Dock")
        XCTAssertTrue(controller.isAwaitingRevealFlightForTesting)
        XCTAssertTrue(controller.isPanelHiddenForTesting, "Main panel must stay dormant during .fromDock carrier flight (no dual Metal)")
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting, "Backing NSPanel must stay ordered out until arrival")
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting, "Transparent main panel must ignore mouse events while revealing")
        XCTAssertEqual(controller.panelAlphaValueForTesting, 0.0, accuracy: 1e-4)
        XCTAssertTrue(flight.isFlying)
        XCTAssertEqual(flight.activeDirection, .fromDock)
        XCTAssertGreaterThan(flight.flightGeneration, genAfterHide)
        XCTAssertGreaterThan(
            flight.displayLinkCreationCountForTesting,
            hideDisplayLinkCreations,
            "Reversal must invalidate prior DisplayLink and create a fresh screen-bound link"
        )
        let reversedStartCenter = try XCTUnwrap(flight.activeFlightCenter)
        XCTAssertEqual(reversedStartCenter.x, midAirCenter.x, accuracy: 1.0, "Reversal must start seamlessly from live mid-air position")
        XCTAssertEqual(reversedStartCenter.y, midAirCenter.y, accuracy: 1.0, "Reversal must start seamlessly from live mid-air position")
        let reversedStartVelocity = try XCTUnwrap(flight.activeFlightVelocity)
        XCTAssertLessThan(reversedStartVelocity.dy, -100, "Mid-air reversal must preserve first-order launch velocity continuously")

        // Toggling visibility while awaiting reveal must recognize reveal state and cleanly reverse back to .toDock.
        controller.toggleVisibility()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertEqual(flight.activeDirection, .toDock)
        XCTAssertTrue(flight.isFlying)

        // Reveal again and step to completion: restores alpha=1, ignoresMouseEvents=false, isPanelHidden=false, 0 FPS carrier.
        controller.show()
        XCTAssertEqual(flight.activeDirection, .fromDock)
        let arrivedSample = try XCTUnwrap(flight.stepFlightForTesting(elapsed: 0.35))
        XCTAssertTrue(arrivedSample.isComplete)
        XCTAssertFalse(flight.isFlying)
        XCTAssertFalse(controller.flightCarrierPanelForTesting.isVisible)
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting, "Completed flight must pause DisplayLink cleanly (0 FPS)")
        XCTAssertFalse(controller.isPanelHiddenForTesting)
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertFalse(controller.panelIgnoresMouseEventsForTesting)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 1.0, accuracy: 1e-4)

        // 3. Rapid Show -> Hide -> focusTextInput() cancels flight immediately and keeps panel opaque & key-ready.
        controller.hide()
        XCTAssertTrue(flight.isFlying)
        controller.show()
        XCTAssertEqual(flight.activeDirection, .fromDock)
        let genBeforeFocus = flight.flightGeneration
        controller.focusTextInput()
        XCTAssertFalse(flight.isFlying)
        XCTAssertGreaterThan(flight.flightGeneration, genBeforeFocus)
        XCTAssertFalse(controller.isPanelHiddenForTesting)
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertFalse(controller.panelIgnoresMouseEventsForTesting)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 1.0, accuracy: 1e-4)
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting)
        XCTAssertFalse(controller.flightCarrierPanelForTesting.isVisible)

        // 4. Reduce Motion skips flight animation completely and snaps cleanly with 0 FPS.
        controller.reduceMotionProvider = { true }
        controller.hide()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(flight.isFlying, "Reduce Motion must skip .toDock flight animation")
        XCTAssertFalse(controller.flightCarrierPanelForTesting.isVisible)
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting)

        controller.show()
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertFalse(controller.panelIgnoresMouseEventsForTesting)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 1.0, accuracy: 1e-4, "Reduce Motion must reveal panel instantaneously")
        XCTAssertFalse(flight.isFlying, "Reduce Motion must skip .fromDock flight animation")
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting)

        controller.hide()
    }

    func testCapsuleDeformedContourShapeBendsLocallyWithoutDistortingContent() {
        let bleed: CGFloat = 18
        for capsuleSize in [CGSize(width: 248, height: 44), CGSize(width: 384, height: 76)] {
            let canvas = CGRect(
                x: 0,
                y: 0,
                width: capsuleSize.width + bleed * 2,
                height: capsuleSize.height + bleed * 2
            )

            let restShape = BlossomFlexContourShape(capsuleSize: capsuleSize, cornerRadius: 22, flex: .zero)
            let restBounds = restShape.path(in: canvas).boundingRect
            XCTAssertEqual(restBounds.width, capsuleSize.width, accuracy: 0.5)
            XCTAssertEqual(restBounds.height, capsuleSize.height, accuracy: 0.5)
            XCTAssertEqual(restBounds.midX, canvas.midX, accuracy: 0.5)
            XCTAssertEqual(restBounds.midY, canvas.midY, accuracy: 0.5)

            // Right-top shoulder pull stretches right & top edge locally while preserving strict positive winding.
            let pull = BlossomFlexState(pullPoint: SIMD2(1, 0.5), pullDisplacement: SIMD2(1, 0.4))
            let flexedShape = BlossomFlexContourShape(capsuleSize: capsuleSize, cornerRadius: 22, flex: pull)
            let flexedBounds = flexedShape.path(in: canvas).boundingRect
            let rightExpansion = flexedBounds.maxX - restBounds.maxX
            let leftShift = abs(flexedBounds.minX - restBounds.minX)
            XCTAssertGreaterThan(rightExpansion, 8.0, "Pulled right shoulder must visibly deform outward for \(capsuleSize)")
            XCTAssertGreaterThan(rightExpansion, leftShift * 1.5, "Deformation must remain localized to the pulled shoulder")
            XCTAssertLessThan(flexedBounds.minY, restBounds.minY - 1.5, "Upward pull must bend top shoulder upward in SwiftUI coords")

            // Verify strict counterclockwise positive winding for every adjacent contour vertex pair.
            let pts = BlossomContour.flexedRoundedRectPoints(size: capsuleSize, cornerRadius: 22, flex: pull)
            for i in pts.indices {
                let a = pts[i]
                let b = pts[(i + 1) % pts.count]
                XCTAssertGreaterThan(a.x * b.y - a.y * b.x, 0, "Capsule contour winding must stay strictly positive at vertex \(i)")
            }

            // Continuity guard on multi-line composing capsule: tiny flex must stay close to resting bounds (no corner jump).
            let tinyPull = BlossomFlexState(pullPoint: SIMD2(1, 0), pullDisplacement: SIMD2(0.002, 0))
            let tinyBounds = BlossomFlexContourShape(capsuleSize: capsuleSize, cornerRadius: 22, flex: tinyPull)
                .path(in: canvas)
                .boundingRect
            XCTAssertEqual(tinyBounds.width, restBounds.width, accuracy: 0.5)
            XCTAssertEqual(tinyBounds.height, restBounds.height, accuracy: 0.5)
        }
    }

    @MainActor
    func testReleaseFocusNeverResurrectsHiddenPanelDuringHideOrFlight() throws {
        _ = NSApplication.shared
        let suiteName = "skydive.releasefocus.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        controller.reduceMotionProvider = { false }
        let flight = controller.flightControllerForTesting

        controller.focusTextInput()
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertTrue(state.isTextComposing)

        // Hide while composing -> launches .toDock flight and orders out backing panel.
        controller.hide()
        XCTAssertFalse(controller.isPanelVisible)
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting)
        XCTAssertTrue(flight.isFlying)
        XCTAssertEqual(flight.activeDirection, .toDock)

        // Late ASR Final calling releaseFocusAndRestoreExternalApp() mid-hide-flight must NEVER resurrect panel!
        controller.releaseFocusAndRestoreExternalApp()
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting, "releaseFocusAndRestoreExternalApp must not resurrect panel during .toDock flight")
        XCTAssertFalse(controller.isPanelVisible)

        // After .toDock completes and panel is hidden at rest, calling releaseFocus must still keep it hidden.
        _ = flight.stepFlightForTesting(elapsed: 0.4)
        XCTAssertFalse(flight.isFlying)
        controller.releaseFocusAndRestoreExternalApp()
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting, "releaseFocusAndRestoreExternalApp must not resurrect hidden panel")
        XCTAssertFalse(controller.isPanelVisible)

        // During .fromDock reveal flight, releaseFocus must not prematurely order the backing panel front.
        controller.show()
        XCTAssertTrue(controller.isAwaitingRevealFlightForTesting)
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting)
        controller.releaseFocusAndRestoreExternalApp()
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting, "releaseFocus must not prematurely show panel mid-reveal flight")

        flight.cancel()
        controller.hide()
    }

    @MainActor
    func testRevealFlightTimeoutSafetyNetRestoresPanelAndTearsDownCarrierWhenDisplayLinkStalls() async throws {
        _ = NSApplication.shared
        let suiteName = "skydive.timeout.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(userDefaults: defaults)
        let controller = ComposerPanelController(state: state)
        let flight = controller.flightControllerForTesting
        flight.disableDisplayLinkForTesting = true
        flight.flightDurationOverrideForTesting = 0.05
        flight.safetyTimeoutMarginSeconds = 0.04

        // Cold show then instant hide so next show() triggers animated .fromDock reveal.
        controller.reduceMotionProvider = { true }
        controller.show()
        controller.hide()
        XCTAssertFalse(controller.isPanelVisible)

        // Trigger reveal with DisplayLink disabled (simulating a stalled display clock across screen switch).
        controller.reduceMotionProvider = { false }
        controller.show()
        XCTAssertTrue(controller.isPanelVisible)
        XCTAssertTrue(controller.isAwaitingRevealFlightForTesting)
        XCTAssertTrue(controller.isPanelHiddenForTesting)
        XCTAssertFalse(controller.isBackingPanelVisibleForTesting)
        XCTAssertTrue(controller.panelIgnoresMouseEventsForTesting)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 0.0, accuracy: 1e-4)
        XCTAssertTrue(flight.isFlying)

        // Wait for generation-scoped timeout fallback (~90ms) to recover automatically without any DisplayLink ticks.
        var recovered = false
        for _ in 0..<40 {
            if !flight.isFlying && controller.isBackingPanelVisibleForTesting {
                recovered = true
                break
            }
            try await Task.sleep(nanoseconds: 15_000_000)
        }
        XCTAssertTrue(recovered, "Generation-scoped reveal timeout must recover even if DisplayLink never ticks")
        XCTAssertFalse(controller.isAwaitingRevealFlightForTesting)
        XCTAssertFalse(controller.isPanelHiddenForTesting)
        XCTAssertTrue(controller.isBackingPanelVisibleForTesting)
        XCTAssertFalse(controller.panelIgnoresMouseEventsForTesting)
        XCTAssertEqual(controller.panelAlphaValueForTesting, 1.0, accuracy: 1e-4)
        XCTAssertFalse(controller.flightCarrierPanelForTesting.isVisible)
        XCTAssertTrue(flight.isDisplayLinkPausedForTesting)

        controller.reduceMotionProvider = { true }
        controller.hide()
    }

    @MainActor
    func testFlightControllerDeallocatesWithoutRetainCycle() {
        _ = NSApplication.shared
        weak var weakFlight: ComposerFlightController?
        autoreleasepool {
            let flight = ComposerFlightController()
            weakFlight = flight
            flight.flyToDock(
                from: CGPoint(x: 756, y: 900),
                screen: nil,
                surfaceState: BlossomSurfaceState(blossomProgress: 1, blossomDiameter: 68, isVoiceActive: true),
                reduceMotion: false
            )
            XCTAssertTrue(flight.isFlying)
            flight.cancel()
            XCTAssertFalse(flight.isFlying)
            XCTAssertTrue(flight.isDisplayLinkPausedForTesting)
        }
        XCTAssertNil(weakFlight, "ComposerFlightController must deallocate cleanly without CADisplayLink retain cycles")
    }
}
