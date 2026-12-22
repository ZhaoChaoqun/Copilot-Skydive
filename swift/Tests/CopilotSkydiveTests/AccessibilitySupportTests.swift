import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

final class AccessibilitySupportTests: XCTestCase {

    // MARK: - 1. Role Classification, Actions, Values & Node Formatting

    func testAccessibilityRoleClassificationValuesAndActions() {
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXWindow"), .window)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXButton"), .button)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXTextField"), .textInput)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXSearchField"), .textInput)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXStaticText"), .staticText)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXLink"), .link)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXMenuBar"), .menu)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXMenuItem"), .menuItem)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXOutline"), .list)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXRadioButton", subrole: "AXTabButton"), .tab)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXRadioButton", subrole: nil), .checkbox)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXCheckBox"), .checkbox)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXSlider"), .slider)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXImage"), .image)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXScrollArea"), .group)
        XCTAssertEqual(AccessibilityRoleKind.classify(role: "AXCustomWidget"), .other)

        XCTAssertEqual(AccessibilityPresentationValue.text("hello").rendered, "\"hello\"")
        XCTAssertEqual(AccessibilityPresentationValue.bool(true).rendered, "true")
        XCTAssertEqual(AccessibilityPresentationValue.bool(false).rendered, "false")
        XCTAssertEqual(AccessibilityPresentationValue.number(42.5).rendered, "42.50")

        XCTAssertEqual(AccessibilityPresentationAction(rawAXAction: "AXPress"), .press)
        XCTAssertEqual(AccessibilityPresentationAction(rawAXAction: "AXConfirm"), .confirm)
        XCTAssertEqual(AccessibilityPresentationAction(rawAXAction: "AXShowMenu"), .showMenu)
        XCTAssertNil(AccessibilityPresentationAction(rawAXAction: "AXUnknown"))
    }

    func testAccessibilityTreePresentationFormatsHierarchyRolesTitlesValuesFramesAndFiltersNoise() {
        let saveButton = AccessibilityNode(
            id: "n4",
            role: "AXButton",
            roleKind: .button,
            title: "Save",
            isEnabled: true,
            isFocused: false,
            frame: CGRect(x: 420, y: 80, width: 90, height: 32),
            actions: [.press]
        )
        let disabledCancel = AccessibilityNode(
            id: "n5",
            role: "AXButton",
            roleKind: .button,
            title: "Cancel",
            isEnabled: false,
            frame: CGRect(x: 320, y: 80, width: 90, height: 32),
            actions: [.press]
        )
        let searchField = AccessibilityNode(
            id: "n3",
            role: "AXTextField",
            roleKind: .textInput,
            descriptionText: "Query",
            value: .text("swift test"),
            selectedText: "test",
            isEnabled: true,
            isFocused: true,
            frame: CGRect(x: 40, y: 80, width: 260, height: 32),
            actions: [.confirm]
        )
        // Unlabeled structural group should be elided while its informative children are promoted cleanly
        let noisyGroup = AccessibilityNode(
            id: "n2",
            role: "AXGroup",
            roleKind: .group,
            children: [searchField, disabledCancel, saveButton]
        )
        let rootWindow = AccessibilityNode(
            id: "n1",
            role: "AXWindow",
            roleKind: .window,
            title: "Editor",
            frame: CGRect(x: 0, y: 0, width: 800, height: 600),
            children: [noisyGroup]
        )

        let focused = EditableTextObject(
            role: "AXTextField",
            title: "Query",
            value: "swift test",
            selectedText: "test",
            frame: searchField.frame
        )
        let snapshot = UIElementTreeTransaction.Snapshot(
            appName: "Notes",
            bundleID: "com.apple.Notes",
            pid: 501,
            windowTitle: "Editor",
            focusedElement: focused,
            rootNode: rootWindow,
            nodeCount: 5,
            truncated: false
        )

        let lines = AccessibilityTreePresentation.renderLines(from: snapshot)
        XCTAssertEqual(lines[0], "App: Notes — Window: \"Editor\"")
        XCTAssertEqual(lines[1], "Focused: AXTextField \"Query\" value=\"swift test\" selected=\"test\"")
        XCTAssertEqual(lines[2], "- AXWindow \"Editor\" (0,0,800x600)")
        XCTAssertEqual(lines[3], "  - AXTextField [focused] \"Query\" val=\"swift test\" (40,80,260x32)")
        XCTAssertEqual(lines[4], "  - AXButton [disabled] \"Cancel\" (320,80,90x32)")
        XCTAssertEqual(lines[5], "  - AXButton \"Save\" (420,80,90x32)")
        XCTAssertFalse(lines.contains(where: { $0.contains("AXGroup") }), "Empty structural AXGroup noise should be omitted")

        // Structural signature check
        XCTAssertEqual(searchField.structuralSignature, "AXTextField*|Query|\"swift test\"@40,80,260x32")
    }

    // MARK: - 2. Snapshot Diffing (Unchanged, Added, Removed, Value-Changed, App Switch)

    func testSnapshotDiffingUnchangedAddedRemovedAndValueChanged() throws {
        let presentation = AccessibilityTreePresentation(defaultLineBudget: 80)

        let snap1 = UIElementTreeTransaction.Snapshot(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            pid: 700,
            windowTitle: "Home",
            rootNode: AccessibilityNode(
                id: "n1",
                role: "AXWindow",
                roleKind: .window,
                title: "Home",
                children: [
                    AccessibilityNode(id: "n2", role: "AXTextField", roleKind: .textInput, title: "Address", value: .text("https://a.example")),
                    AccessibilityNode(id: "n3", role: "AXButton", roleKind: .button, title: "Reload"),
                    AccessibilityNode(id: "n4", role: "AXButton", roleKind: .button, title: "OldBanner"),
                ]
            ),
            nodeCount: 4
        )

        // First call returns full tree
        let firstOutput = presentation.present(snapshot: snap1)
        XCTAssertTrue(firstOutput.hasPrefix("App: Safari — Window: \"Home\""))
        XCTAssertTrue(firstOutput.contains("OldBanner"))

        // Identical snapshot returns unchanged notice
        let unchangedOutput = presentation.present(snapshot: snap1)
        XCTAssertEqual(unchangedOutput, "Accessibility tree unchanged (Safari).")

        // Second snapshot: Address value changed, OldBanner removed, Download added
        let snap2 = UIElementTreeTransaction.Snapshot(
            appName: "Safari",
            bundleID: "com.apple.Safari",
            pid: 700,
            windowTitle: "Home",
            rootNode: AccessibilityNode(
                id: "n1",
                role: "AXWindow",
                roleKind: .window,
                title: "Home",
                children: [
                    AccessibilityNode(id: "n2", role: "AXTextField", roleKind: .textInput, title: "Address", value: .text("https://b.example")),
                    AccessibilityNode(id: "n3", role: "AXButton", roleKind: .button, title: "Reload"),
                    AccessibilityNode(id: "n5", role: "AXButton", roleKind: .button, title: "Download"),
                ]
            ),
            nodeCount: 4
        )

        let diffOutput = presentation.present(snapshot: snap2)
        XCTAssertTrue(diffOutput.hasPrefix("Accessibility diff (Safari):"))
        XCTAssertTrue(diffOutput.contains("-   - AXTextField \"Address\" val=\"https://a.example\""))
        XCTAssertTrue(diffOutput.contains("+   - AXTextField \"Address\" val=\"https://b.example\""))
        XCTAssertTrue(diffOutput.contains("-   - AXButton \"OldBanner\""))
        XCTAssertTrue(diffOutput.contains("+   - AXButton \"Download\""))
        XCTAssertFalse(diffOutput.contains("Reload"), "Unchanged nodes must not appear in diff")

        // App switch (different PID) resets diffing and outputs full tree
        let snapOtherApp = UIElementTreeTransaction.Snapshot(
            appName: "Finder",
            bundleID: "com.apple.finder",
            pid: 888,
            windowTitle: "Desktop",
            rootNode: AccessibilityNode(id: "n1", role: "AXWindow", roleKind: .window, title: "Desktop"),
            nodeCount: 1
        )
        let switchedOutput = presentation.present(snapshot: snapOtherApp)
        XCTAssertTrue(switchedOutput.hasPrefix("App: Finder — Window: \"Desktop\""))

        // Explicit reset forces full render on next snapshot
        presentation.reset()
        let postReset = presentation.present(snapshot: snapOtherApp)
        XCTAssertTrue(postReset.hasPrefix("App: Finder — Window: \"Desktop\""))
    }

    // MARK: - 3. Line Budget Enforcement & Compact Summary Fallback

    func testDiffLinesThrowsBudgetExceededAndPresentFallsBackToCompactSummary() {
        let prev = (1...12).map { "  - AXButton \"Old \($0)\"" }
        let curr = (1...12).map { "  - AXButton \"New \($0)\"" }

        XCTAssertThrowsError(try AccessibilityTreePresentation.diffLines(previous: prev, current: curr, lineBudget: 10)) { error in
            guard let exceeded = error as? AccessibilityDifferenceLineBudgetExceeded else {
                XCTFail("Expected AccessibilityDifferenceLineBudgetExceeded, got \(error)")
                return
            }
            XCTAssertEqual(exceeded.actualLines, 24)
            XCTAssertEqual(exceeded.budget, 10)
            XCTAssertEqual(exceeded.errorDescription, "Accessibility diff exceeded line budget (24 > 10).")
        }

        // Verify `present` catches budget exceeded and emits compact fallback
        let presentation = AccessibilityTreePresentation(defaultLineBudget: 10)
        let beforeChildren = (1...8).map { i in
            AccessibilityNode(id: "a\(i)", role: "AXButton", roleKind: .button, title: "Before \(i)")
        }
        let afterChildren = (1...8).map { i in
            AccessibilityNode(id: "b\(i)", role: "AXButton", roleKind: .button, title: "After \(i)")
        }
        let snapA = UIElementTreeTransaction.Snapshot(
            appName: "Terminal",
            bundleID: "com.apple.Terminal",
            pid: 901,
            windowTitle: "zsh",
            rootNode: AccessibilityNode(id: "root", role: "AXWindow", roleKind: .window, title: "zsh", children: beforeChildren),
            nodeCount: 9
        )
        let snapB = UIElementTreeTransaction.Snapshot(
            appName: "Terminal",
            bundleID: "com.apple.Terminal",
            pid: 901,
            windowTitle: "zsh",
            rootNode: AccessibilityNode(id: "root", role: "AXWindow", roleKind: .window, title: "zsh", children: afterChildren),
            nodeCount: 9
        )

        _ = presentation.present(snapshot: snapA, lineBudget: 10)
        let fallback = presentation.present(snapshot: snapB, lineBudget: 10)
        XCTAssertTrue(fallback.contains("Accessibility diff exceeded budget"))
        XCTAssertTrue(fallback.contains("showing compact snapshot:"))
        XCTAssertTrue(fallback.contains("App: Terminal — Window: \"zsh\""))
    }

    // MARK: - 4. `UIElementTreeTransaction` Mock Traversal, `LMReadableElement`, `VirtualCursor` & `focusedSummary`

    func testUIElementTreeTransactionMockTraversalBudgetsAndReadableExtraction() {
        let leafText = MockUIElement(
            role: "AXTextField",
            title: "Username",
            valueText: "  alice@example.com  ",
            selectedText: "alice",
            isEnabled: true,
            isFocused: true,
            frame: CGRect(x: 100, y: 120, width: 220, height: 28),
            actions: ["AXConfirm", "AXUnsupported"]
        )
        let submitBtn = MockUIElement(
            role: "AXButton",
            title: "Sign In",
            frame: CGRect(x: 100, y: 170, width: 120, height: 32),
            actions: ["AXPress"]
        )
        let mockRoot = MockUIElement(
            role: "AXWindow",
            title: "Login\nDialog",
            frame: CGRect(x: 0, y: 0, width: 500, height: 400),
            children: [
                MockUIElement(role: "AXGroup", children: [leafText, submitBtn])
            ]
        )

        let tx = UIElementTreeTransaction(budget: .init(maxDepth: 5, maxNodes: 50))
        let snapshot = tx.capture(root: mockRoot, appName: "Mail", bundleID: "com.apple.mail", pid: 42)

        XCTAssertEqual(snapshot.appName, "Mail")
        XCTAssertEqual(snapshot.windowTitle, "Login Dialog")
        XCTAssertEqual(snapshot.nodeCount, 4)
        XCTAssertFalse(snapshot.truncated)

        // Focused element auto-detected during walk
        XCTAssertEqual(snapshot.focusedElement?.role, "AXTextField")
        XCTAssertEqual(snapshot.focusedElement?.title, "Username")
        XCTAssertEqual(snapshot.focusedElement?.value, "  alice@example.com  ")
        XCTAssertEqual(snapshot.focusedElement?.selectedText, "alice")

        // Verify Tier 2 single-line focused summary
        let summary = AccessibilityTreePresentation.focusedSummary(from: snapshot)
        XCTAssertEqual(summary, "Mail | window=\"Login Dialog\" | focused=AXTextField(\"Username\") selection=\"alice\"")
        XCTAssertNil(AccessibilityTreePresentation.focusedSummary(from: nil))

        // Verify flat LMReadableElement extraction and VirtualCursor
        let readable = AccessibilityTreePresentation.readableElements(from: snapshot, limit: 10)
        XCTAssertEqual(readable.count, 3)
        XCTAssertEqual(readable[0], LMReadableElement(role: "AXWindow", label: "Login Dialog", value: nil, frame: CGRect(x: 0, y: 0, width: 500, height: 400), isFocused: false))
        XCTAssertEqual(readable[1], LMReadableElement(role: "AXTextField", label: "Username", value: "\"alice@example.com\"", frame: CGRect(x: 100, y: 120, width: 220, height: 28), isFocused: true))
        XCTAssertEqual(readable[2], LMReadableElement(role: "AXButton", label: "Sign In", value: nil, frame: CGRect(x: 100, y: 170, width: 120, height: 32), isFocused: false))

        let focusedNode = snapshot.rootNode?.children.first?.children.first
        XCTAssertEqual(focusedNode?.actions, [.confirm])
        let cursor = VirtualCursor(focusedNodeID: focusedNode?.id, frame: focusedNode?.frame)
        XCTAssertEqual(cursor.focusedNodeID, "n3")
        XCTAssertEqual(cursor.frame, CGRect(x: 100, y: 120, width: 220, height: 28))

        // Verify `maxDepth` truncation
        let shallowTx = UIElementTreeTransaction(budget: .init(maxDepth: 1, maxNodes: 50))
        let shallowSnap = shallowTx.capture(root: mockRoot, appName: "Mail", pid: 42)
        XCTAssertTrue(shallowSnap.truncated)
        XCTAssertEqual(shallowSnap.nodeCount, 2) // root + AXGroup only

        // Verify `maxNodes` truncation
        let tinyTx = UIElementTreeTransaction(budget: .init(maxDepth: 8, maxNodes: 3))
        let tinySnap = tinyTx.capture(root: mockRoot, appName: "Mail", pid: 42)
        XCTAssertTrue(tinySnap.truncated)
        XCTAssertEqual(tinySnap.nodeCount, 3)
    }
}
