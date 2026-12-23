import AppKit
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class Issue5MenuBarDisplaySettingsTests: XCTestCase {

    @MainActor
    private func makeIsolatedState() throws -> (state: AppState, cleanup: () -> Void) {
        let suiteName = "skydive.test.issue5.menubar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let state = AppState(userDefaults: defaults)
        return (state, { defaults.removePersistentDomain(forName: suiteName) })
    }

    // MARK: - P2 #6b: MenuBarController multi-display settings submenu

    @MainActor
    func testMenuBarControllerDisplaySubmenuTogglesPreferencesAndRefreshesOnlineDisplays() async throws {
        _ = NSApplication.shared
        let (state, cleanup) = try makeIsolatedState()
        defer { cleanup() }

        let d1 = DisplayDescriptor(
            displayID: 101,
            bounds: CGRect(x: 0, y: 0, width: 1512, height: 982),
            isMain: true,
            name: "Built-in Retina Display"
        )
        let d2 = DisplayDescriptor(
            displayID: 202,
            bounds: CGRect(x: 1512, y: 0, width: 1920, height: 1080),
            isMain: false,
            name: "Studio Display"
        )
        let d3 = DisplayDescriptor(
            displayID: 303,
            bounds: CGRect(x: 3432, y: 0, width: 2560, height: 1440),
            isMain: false,
            name: "LG UltraFine"
        )

        var currentDisplays = [d1, d2]
        let menuBar = MenuBarController(state: state, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }

        menuBar.onlineDisplaysProvider = { currentDisplays }
        let submenu = try XCTUnwrap(menuBar.displaySubmenuForTesting)
        menuBar.menuNeedsUpdate(submenu)

        // Initial defaults: followsDisplays = true, singleDisplayMode = false (auto mode on).
        XCTAssertEqual(menuBar.followsDisplaysMenuState, .on)
        XCTAssertEqual(menuBar.autoMultiDisplayMenuState, .on)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 101), .off)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 202), .off)

        // Toggle "跟随鼠标所在屏幕" via menu action.
        let followsIndex = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title == "跟随鼠标所在屏幕" }))
        submenu.performActionForItem(at: followsIndex)
        XCTAssertFalse(state.followsDisplays)
        XCTAssertEqual(menuBar.followsDisplaysMenuState, .off)

        // Select secondary locked display via menu action.
        let lockD2Index = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title.contains("Studio Display") }))
        submenu.performActionForItem(at: lockD2Index)
        XCTAssertTrue(state.singleDisplayMode)
        XCTAssertEqual(state.selectedDisplayID, 202)
        XCTAssertEqual(menuBar.autoMultiDisplayMenuState, .off)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 202), .on)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 101), .off)

        // Return to "多屏自动模式" via menu action.
        let autoIndex = try XCTUnwrap(submenu.items.firstIndex(where: { $0.title == "多屏自动模式" }))
        submenu.performActionForItem(at: autoIndex)
        XCTAssertFalse(state.singleDisplayMode)
        XCTAssertNil(state.selectedDisplayID)
        XCTAssertEqual(menuBar.autoMultiDisplayMenuState, .on)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 202), .off)

        // External AppState mutations sync checkmarks via Combine.
        state.followsDisplays = true
        state.selectedDisplayID = 101
        state.singleDisplayMode = true
        let synced = await waitUntil {
            await MainActor.run {
                menuBar.followsDisplaysMenuState == .on
                    && menuBar.autoMultiDisplayMenuState == .off
                    && menuBar.lockedDisplayMenuState(for: 101) == .on
            }
        }
        XCTAssertTrue(synced, "Combine bindings must sync display menu checkmarks on external AppState changes")

        // Hot-plugging a 3rd display refreshes menu items dynamically via menuNeedsUpdate.
        currentDisplays = [d1, d2, d3]
        menuBar.menuNeedsUpdate(submenu)
        XCTAssertTrue(submenu.items.contains(where: { $0.title.contains("LG UltraFine") }))
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 303), .off)
        XCTAssertEqual(menuBar.lockedDisplayMenuState(for: 101), .on)
    }
}
