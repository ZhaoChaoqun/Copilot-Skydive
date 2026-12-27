import CoreGraphics
import XCTest
@testable import CopilotSkydive

final class CaptureStreamLifecycleTests: XCTestCase {
    private final class SampleStream: DisplayCaptureStream, @unchecked Sendable {
        let displayID: CGDirectDisplayID
        let snapshot: CaptureVisibleOverlayWindowRegistry.Snapshot
        private let lock = NSLock()
        private var stopped = false

        init(_ displayID: CGDirectDisplayID, snapshot: CaptureVisibleOverlayWindowRegistry.Snapshot) {
            self.displayID = displayID
            self.snapshot = snapshot
        }

        var isStopped: Bool { lock.withLock { stopped } }
        func stopSampling() async { lock.withLock { stopped = true } }
    }

    /// Hold a selected startCapture completion, even after cancellation, as WindowServer can.
    private actor Starter {
        enum StartError: Error { case unavailable }
        let overlays = CaptureVisibleOverlayWindowRegistry()
        private(set) var attempts: [SampleStream] = []
        private let pauseAt: Int
        private let failures: Set<Int>
        private var gate: CheckedContinuation<Void, Never>?

        init(pauseAt: Int, failures: Set<Int> = []) {
            self.pauseAt = pauseAt
            self.failures = failures
        }

        func start(_ id: CGDirectDisplayID) async throws -> ScreenCaptureManager.StartedStream {
            let stream = SampleStream(id, snapshot: overlays.snapshot)
            attempts.append(stream)
            let index = attempts.count
            if index == pauseAt {
                await withCheckedContinuation { gate = $0 }
            }
            if failures.contains(index) { throw StartError.unavailable }
            return .init(source: stream, pixelWidth: 1280, overlays: stream.snapshot)
        }

        func resume() {
            gate?.resume()
            gate = nil
        }
    }

    func testWarmUpRetriesStaleSnapshotWithoutAnotherScreenshot() async throws {
        let starter = Starter(pauseAt: 1)
        let registry = starter.overlays
        let manager = ScreenCaptureManager(overlays: registry) { try await starter.start($0) }
        defer { manager.stopStream() }
        let warmUp = try XCTUnwrap(manager.requestStream(for: 7))
        let paused = await waitUntil { await starter.attempts.count == 1 }
        XCTAssertTrue(paused)
        registry.setWindowNumbers([42], for: ObjectIdentifier(self))
        await starter.resume()
        await warmUp.value
        let attempts = await starter.attempts
        XCTAssertEqual(attempts.map { $0.snapshot.windowIDs }, [[], [42]])
        XCTAssertEqual(attempts.map(\.isStopped), [true, false])
        XCTAssertNil(manager.requestStream(for: 7))
    }

    func testConcurrentRefreshesConvergeAfterSnapshotChangesMidStart() async throws {
        let starter = Starter(pauseAt: 2)
        let registry = starter.overlays
        let manager = ScreenCaptureManager(overlays: registry) { try await starter.start($0) }
        defer { manager.stopStream() }
        XCTAssertNil(manager.requestStream(for: 1, onlyIfEnabled: true))
        await manager.requestStream(for: 1)?.value
        registry.setWindowNumbers([11], for: ObjectIdentifier(self))
        let refresh = try XCTUnwrap(manager.requestStream(for: 1, onlyIfEnabled: true))
        let paused = await waitUntil { await starter.attempts.count == 2 }
        XCTAssertTrue(paused)
        let original = await starter.attempts.first
        XCTAssertEqual(original?.isStopped, false)

        DispatchQueue.concurrentPerform(iterations: 12) { _ in
            manager.requestStream(for: 2, onlyIfEnabled: true)
        }
        registry.setWindowNumbers([11, 22], for: ObjectIdentifier(self))
        await starter.resume()
        await refresh.value
        let attempts = await starter.attempts
        XCTAssertEqual(attempts.map(\.displayID), [1, 1, 2])
        XCTAssertEqual(attempts.map(\.isStopped), [true, true, false])
        XCTAssertTrue(attempts.last?.snapshot === registry.snapshot)
        XCTAssertNil(manager.requestStream(for: 2), "The replacement must be reusable")
    }

    func testForcedCaptureCanRecoverWhenStartFailedAndNoStreamIsInstalled() async throws {
        let starter = Starter(pauseAt: 1, failures: [1, 2])
        let registry = starter.overlays
        let manager = ScreenCaptureManager(overlays: registry) { try await starter.start($0) }
        defer { manager.stopStream() }
        let warmUp = try XCTUnwrap(manager.requestStream(for: 1))
        let paused = await waitUntil { await starter.attempts.count == 1 }
        XCTAssertTrue(paused)
        registry.setWindowNumbers([42], for: ObjectIdentifier(self))
        XCTAssertNotNil(manager.requestStream(for: 1, onlyIfEnabled: true))
        await starter.resume()
        await warmUp.value
        let failed = await starter.attempts
        XCTAssertEqual(failed.map { $0.snapshot.windowIDs }, [[], [42]])

        let retry = try XCTUnwrap(manager.requestStream(for: 1, onlyIfEnabled: true))
        await retry.value
        XCTAssertNil(manager.requestStream(for: 1), "A forced capture must revive the sampler even on a cache hit")
    }

    func testStopRevokesPendingStartWithoutStoppingNewerStream() async throws {
        let starter = Starter(pauseAt: 1)
        let manager = ScreenCaptureManager(overlays: starter.overlays) { try await starter.start($0) }
        defer { manager.stopStream() }
        let first = try XCTUnwrap(manager.requestStream(for: 1))
        let paused = await waitUntil { await starter.attempts.count == 1 }
        XCTAssertTrue(paused)
        manager.stopStream()
        XCTAssertNil(manager.requestStream(for: 1, onlyIfEnabled: true))
        await manager.requestStream(for: 2)?.value
        await starter.resume()
        await first.value
        let attempts = await starter.attempts
        XCTAssertEqual(attempts.map(\.displayID), [1, 2])
        XCTAssertEqual(attempts.map(\.isStopped), [true, false])
        XCTAssertNil(manager.requestStream(for: 2))
    }
}
