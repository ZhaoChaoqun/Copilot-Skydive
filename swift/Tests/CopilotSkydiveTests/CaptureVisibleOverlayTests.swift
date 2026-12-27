import CoreGraphics
import XCTest
@testable import CopilotSkydive

final class CaptureVisibleOverlayTests: XCTestCase {
    private struct Window: CaptureWindowIdentity, Equatable {
        let windowID: CGWindowID
        let ownerPID: pid_t?
    }

    func testApplicationExclusionFailsClosedWithoutOurProcess() throws {
        let ownPID: pid_t = 42
        let missingSelf: [[pid_t]] = [[], [1, 2]]
        for pids in missingSelf {
            XCTAssertThrowsError(
                try excludedCaptureApplications(from: pids, ownPID: ownPID, processID: \.self)
            ) { error in
                XCTAssertEqual((error as NSError).domain, "CopilotSkydive.Capture")
                XCTAssertEqual((error as NSError).code, -5)
            }
        }
        XCTAssertEqual(
            try excludedCaptureApplications(from: [1, ownPID, 2], ownPID: ownPID, processID: \.self),
            [ownPID]
        )
    }

    func testExceptionsRequireRegistrationAndVerifiedOwnership() {
        let canvas = Window(windowID: 10, ownerPID: 1)
        let ink = Window(windowID: 20, ownerPID: 1)
        let windows = [
            canvas,
            Window(windowID: 11, ownerPID: 1), // Composer
            Window(windowID: 12, ownerPID: 1), // cursor or click effects
            Window(windowID: 13, ownerPID: 2), // registered ID, now owned by another app
            Window(windowID: 14, ownerPID: nil),
            ink
        ]
        XCTAssertEqual(
            filterExceptedWindows(from: windows, allowedWindowIDs: [10, 13, 14, 20], ownPID: 1),
            [canvas, ink]
        )
        XCTAssertTrue(filterExceptedWindows(from: windows, allowedWindowIDs: [], ownPID: 1).isEmpty)
    }

    func testFilterCacheRebuildsOnlyOnWindowMembershipChanges() async throws {
        let registry = CaptureVisibleOverlayWindowRegistry()
        let cache = DisplayContentFilterCache<Set<CGWindowID>>(overlays: registry)
        let owner = ObjectIdentifier(self)
        var builds = 0
        func check(_ expected: Set<CGWindowID>, builds expectedCount: Int, line: UInt = #line) async throws {
            let previousCount = builds
            let result = try await cache.getOrBuild(for: 7) { snapshot in
                builds += 1
                return (snapshot.windowIDs, true)
            }
            XCTAssertEqual(result.entry, expected, line: line)
            XCTAssertEqual(result.fromCache, previousCount == expectedCount, line: line)
            XCTAssertEqual(builds, expectedCount, line: line)
        }

        try await check([], builds: 1)
        registry.setWindowNumbers([-1, 0, Int.max], for: owner)
        try await check([], builds: 1)
        registry.setWindowNumbers([10], for: owner) // open board
        XCTAssertNil(cache.entry(for: 7))
        try await check([10], builds: 2)
        registry.setWindowNumbers([10, 20], for: owner) // first desktop stroke
        try await check([10, 20], builds: 3)
        registry.setWindowNumbers([20, 10], for: owner) // more strokes
        try await check([10, 20], builds: 3)
        registry.setWindowNumbers([20, 30], for: owner) // replace board, same window count
        try await check([20, 30], builds: 4)
        registry.setWindowNumbers([30], for: owner) // clear ink
        try await check([30], builds: 5)
        registry.setWindowNumbers([], for: owner)
        try await check([], builds: 6)
    }

    func testRemovingOneControllerPreservesOtherWindowsAndSharedIDs() {
        let registry = CaptureVisibleOverlayWindowRegistry()
        let first = ObjectIdentifier(self)
        let second = ObjectIdentifier(registry)
        registry.setWindowNumbers([10, 20], for: first)
        registry.setWindowNumbers([20, 30], for: second)
        XCTAssertEqual(registry.snapshot.windowIDs, [10, 20, 30])
        registry.setWindowNumbers([], for: first)
        XCTAssertEqual(registry.snapshot.windowIDs, [20, 30])
    }

    func testOverlayChangeDuringBuildCannotRepopulateCacheWithOldFilter() async throws {
        let registry = CaptureVisibleOverlayWindowRegistry()
        let cache = DisplayContentFilterCache<Set<CGWindowID>>(overlays: registry)
        let owner = ObjectIdentifier(self)
        registry.setWindowNumbers([10], for: owner)
        let result = try await cache.getOrBuild(for: 7) { snapshot in
            registry.setWindowNumbers([], for: owner)
            return (snapshot.windowIDs, true)
        }
        XCTAssertEqual(result.entry, [])
        XCTAssertEqual(cache.entry(for: 7), [])
    }

    func testFilterCacheStopsAfterFiveUnstableBuildsAndRecovers() async throws {
        let registry = CaptureVisibleOverlayWindowRegistry()
        let cache = DisplayContentFilterCache<Set<CGWindowID>>(overlays: registry)
        let owner = ObjectIdentifier(self)
        var builds = 0
        do {
            _ = try await cache.getOrBuild(for: 7) { snapshot in
                builds += 1
                // A sixth iteration would be stable, so an unbounded retry regression fails without hanging.
                if builds <= 5 { registry.setWindowNumbers([builds], for: owner) }
                return (snapshot.windowIDs, true)
            }
            XCTFail("An unstable filter must not be returned after five invalidated builds")
        } catch DisplayContentFilterCacheError.unstableSnapshot {
            XCTAssertEqual(builds, 5)
        }
        XCTAssertNil(cache.entry(for: 7))
        XCTAssertNil(cache.currentCachedDisplayID)

        let recovered = try await cache.getOrBuild(for: 7) { snapshot in
            (snapshot.windowIDs, true)
        }
        XCTAssertFalse(recovered.fromCache)
        XCTAssertEqual(recovered.entry, [5])
        XCTAssertEqual(cache.entry(for: 7), [5])
    }
}
