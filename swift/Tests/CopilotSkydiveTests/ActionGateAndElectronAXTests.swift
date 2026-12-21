import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import XCTest
@testable import CopilotSkydive

// MARK: - Local Mock Realtime Transport for AgentSession integration tests

private actor GateTestRealtimeTransport: RealtimeTransport {
    struct ScreenAttachmentCall: Sendable {
        let caption: String
        let byteCount: Int
    }

    struct ToolOutputCall: Sendable {
        let callID: String
        let outputJSON: String
        let hasJPEG: Bool
    }

    var isConnected = false
    var eventHandler: (@Sendable (RealtimeEvent) -> Void)?
    var screenAttachments: [ScreenAttachmentCall] = []
    var toolOutputs: [ToolOutputCall] = []
    var userTexts: [String] = []
    var createResponseCount = 0

    func setEventHandler(_ handler: @escaping @Sendable (RealtimeEvent) -> Void) {
        self.eventHandler = handler
    }

    func emit(_ event: RealtimeEvent) {
        eventHandler?(event)
    }

    func connect() async throws { isConnected = true }
    func disconnect() async { isConnected = false }
    func connected() async -> Bool { isConnected }
    func appendAudioPCM16(_ pcmData: Data) async {}

    func sendUserText(_ text: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        userTexts.append(text)
        if triggerResponse { createResponseCount += 1 }
    }

    func sendScreenAttachment(_ jpeg: Data, caption: String) async throws {
        screenAttachments.append(ScreenAttachmentCall(caption: caption, byteCount: jpeg.count))
    }

    func sendToolOutput(callID: String, outputJSON: String, attachedJPEG: Data?, triggerResponse: Bool) async throws {
        toolOutputs.append(ToolOutputCall(callID: callID, outputJSON: outputJSON, hasJPEG: attachedJPEG != nil))
        if triggerResponse { createResponseCount += 1 }
    }

    func createResponse() async throws { createResponseCount += 1 }
    func cancelResponse() async {}
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var _value: T

    init(_ value: T) {
        _value = value
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _value
        }
        set {
            lock.lock()
            _value = newValue
            lock.unlock()
        }
    }

    func mutate(_ block: (inout T) -> Void) {
        lock.lock()
        block(&_value)
        lock.unlock()
    }
}

private func makeTestImage(width: Int = 1600, height: Int = 1000) -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.setFillColor(CGColor(red: 0.12, green: 0.16, blue: 0.24, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return ctx.makeImage()!
}

private func makeTestFrame(
    generation: UInt64,
    activeAppPID: pid_t? = 4201,
    activeWindowID: CGWindowID? = 9001,
    windowFrame: CGRect? = CGRect(x: 100, y: 80, width: 1200, height: 800),
    imageWidth: Int = 1600,
    imageHeight: Int = 1000
) -> CapturedFrame {
    let geom = DisplayGeometry(
        displayID: CGMainDisplayID(),
        originX: 0,
        originY: 0,
        screenWidth: 1728,
        screenHeight: 1117,
        imageWidth: imageWidth,
        imageHeight: imageHeight,
        backingScaleFactor: 2.0
    )
    return CapturedFrame(
        cgImage: makeTestImage(width: 64, height: 40),
        jpegData: Data([0xFF, 0xD8, 0xFF, 0xD9]),
        geometry: geom,
        thumbnail: [UInt8](repeating: 128, count: 64),
        capturedAt: CFAbsoluteTimeGetCurrent(),
        frameGeneration: generation,
        activeWindowID: activeWindowID,
        activeAppPID: activeAppPID,
        windowFrame: windowFrame
    )
}

final class ActionGateAndElectronAXTests: XCTestCase {

    // MARK: - Top 1.1: Frame generation invalidation & window drift blocking

    func testFrameGenerationInvalidationAndWindowDriftBlocking() {
        let inspector = AXInspector()
        let cacheInvalidated = LockedBox(0)
        let gate = ActionGate(
            initialGeneration: 10,
            onInvalidateElementCache: {
                cacheInvalidated.mutate { $0 += 1 }
                inspector.invalidateCache()
            }
        )

        let elem = UIElementInfo(
            id: 7,
            role: "AXButton",
            subrole: "",
            label: "Send",
            value: "",
            frame: CGRect(x: 420, y: 310, width: 80, height: 32),
            focused: false,
            enabled: true
        )
        inspector.storeCachedElements([elem], pid: 4201, frameGeneration: gate.currentGeneration)
        XCTAssertNotNil(inspector.cachedElement(byID: 7, expectedGeneration: 10))
        XCTAssertNil(inspector.cachedElement(byID: 7, expectedGeneration: 11), "Mismatched generation must reject cached #element_id")

        let frame = makeTestFrame(
            generation: gate.currentGeneration,
            activeAppPID: 4201,
            activeWindowID: 9001,
            windowFrame: CGRect(x: 100, y: 80, width: 1200, height: 800)
        )

        // Matching generation + unchanged window (within 6px tolerance) -> allowed
        let slightJitter = WindowSnapshot(
            windowID: 9001,
            pid: 4201,
            frame: CGRect(x: 103, y: 82, width: 1200, height: 800),
            appName: "Microsoft Teams"
        )
        XCTAssertEqual(gate.validateFrame(frame, currentWindow: slightJitter), .allowed)

        // Window PID switched -> blocked as windowDrifted
        let switchedPID = WindowSnapshot(windowID: 9001, pid: 9999, frame: frame.windowFrame, appName: "NotificationCenter")
        XCTAssertEqual(gate.validateFrame(frame, currentWindow: switchedPID).blockReason, .windowDrifted)

        // Window ID switched -> blocked as windowDrifted
        let switchedWinID = WindowSnapshot(windowID: 9002, pid: 4201, frame: frame.windowFrame, appName: "Microsoft Teams")
        XCTAssertEqual(gate.validateFrame(frame, currentWindow: switchedWinID).blockReason, .windowDrifted)

        // Window moved >6px -> blocked as windowDrifted
        let movedWindow = WindowSnapshot(
            windowID: 9001,
            pid: 4201,
            frame: CGRect(x: 140, y: 80, width: 1200, height: 800),
            appName: "Microsoft Teams"
        )
        XCTAssertEqual(gate.validateFrame(frame, currentWindow: movedWindow).blockReason, .windowDrifted)

        // Mutating action advances generation monotonically and invalidates #element_id cache
        let nextGen = gate.advanceGeneration(reason: "click")
        XCTAssertEqual(nextGen, 11)
        XCTAssertEqual(cacheInvalidated.value, 1)
        XCTAssertNil(inspector.cachedElement(byID: 7), "Advancing generation must invalidate cached #element_id entries")
        XCTAssertTrue(gate.isFrameStale(frame))
        XCTAssertEqual(gate.validateFrame(frame, currentWindow: slightJitter).blockReason, .staleFrame)
    }

    // MARK: - Top 1.2: Final-1ms pre-click PID verification & system chrome allowlist

    func testFinal1msVerifyClickTargetAndSystemChromeAllowlist() {
        let gate = ActionGate()
        let pt = CGPoint(x: 640, y: 420)

        // Matching PID -> allowed
        let sameApp = ClickHitProbe(pid: 4201, role: "AXButton", subrole: "", title: "Calendar", bundleID: "com.microsoft.teams2", appName: "Microsoft Teams")
        XCTAssertEqual(gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: false, probe: sameApp), .allowed)

        // Notification banner / modal popup from another PID -> hard blocked
        let bannerHit = ClickHitProbe(pid: 7777, role: "AXWindow", subrole: "AXSystemDialog", title: "Banner", bundleID: "com.apple.notificationcenterui", appName: "Notification Center")
        if case .blocked(let reason, let msg) = gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: false, probe: bannerHit) {
            XCTAssertEqual(reason, .hitTargetMismatch)
            XCTAssertTrue(msg.contains("Notification Center"))
        } else {
            XCTFail("Expected notification banner occlusion to be blocked")
        }

        // Dock hit is blocked by default, allowed ONLY when explicitly permitted
        let dockHit = ClickHitProbe(pid: 500, role: "AXDockItem", subrole: "", title: "Finder", bundleID: "com.apple.dock", appName: "Dock")
        if case .blocked(let reason, _) = gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: false, probe: dockHit) {
            XCTAssertEqual(reason, .hitTargetMismatch)
        } else {
            XCTFail("Expected Dock click to be blocked unless allowSystemChrome is true")
        }
        XCTAssertEqual(gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: true, probe: dockHit), .allowed)

        // Finder / Menu bar allowlist when explicitly targeting system chrome
        let finderHit = ClickHitProbe(pid: 501, role: "AXButton", subrole: "", title: "Desktop", bundleID: "com.apple.finder", appName: "Finder")
        XCTAssertEqual(gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: true, probe: finderHit), .allowed)
        XCTAssertTrue(ActionGate.targetAllowsSystemChrome("Dock 中的 Chrome 图标"))
        XCTAssertTrue(ActionGate.targetAllowsSystemChrome("Finder 侧边栏"))
        XCTAssertFalse(ActionGate.targetAllowsSystemChrome("Teams 发送按钮"))

        // Even with allowSystemChrome=true, arbitrary background app must STILL be blocked
        let randomBgApp = ClickHitProbe(pid: 8888, role: "AXWindow", subrole: "", title: "Slack", bundleID: "com.tinyspeck.slackmacgap", appName: "Slack")
        if case .blocked(let reason, _) = gate.verifyClickTarget(at: pt, expectedPID: 4201, allowSystemChrome: true, probe: randomBgApp) {
            XCTAssertEqual(reason, .hitTargetMismatch)
        } else {
            XCTFail("Arbitrary background app must remain blocked even when allowSystemChrome=true")
        }
    }

    // MARK: - Top 1.3: Pre-typing focused control validation & password field hard blocking

    func testVerifyTextInputTargetHardBlocksPasswordFieldsAndValidatesRoles() {
        let gate = ActionGate()

        // Hard block kAXSecureTextFieldSubrole
        let secureSubrole = FocusedControlInfo(
            pid: 4201,
            role: "AXTextField",
            subrole: kAXSecureTextFieldSubrole as String,
            isValueSettable: true,
            isEditable: true
        )
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: secureSubrole, expectedPID: 4201).blockReason,
            .securePasswordField
        )

        // Hard block AXSecureTextField role
        let secureRole = FocusedControlInfo(pid: 4201, role: "AXSecureTextField", subrole: "", isValueSettable: true, isEditable: true)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: secureRole, expectedPID: 4201).blockReason,
            .securePasswordField
        )

        // Hard block macOS IsSecureEventInputEnabled() even if role looks normal
        let normalField = FocusedControlInfo(pid: 4201, role: "AXTextField", subrole: "", isValueSettable: true, isEditable: true)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: normalField, expectedPID: 4201, secureInputEnabled: true).blockReason,
            .securePasswordField
        )

        // Reject nil focused control & non-editable roles
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: nil, expectedPID: 4201).blockReason,
            .noFocusedEditableControl
        )

        let buttonFocus = FocusedControlInfo(pid: 4201, role: "AXButton", subrole: "", isValueSettable: false, isEditable: false)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: buttonFocus, expectedPID: 4201).blockReason,
            .noFocusedEditableControl
        )

        // Reject cross-app PID drift
        let wrongPIDField = FocusedControlInfo(pid: 9999, role: "AXTextField", subrole: "", isValueSettable: true, isEditable: true)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: wrongPIDField, expectedPID: 4201).blockReason,
            .windowDrifted
        )

        // Accept all supported editable text roles
        for role in ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea", "AXDocument"] {
            let info = FocusedControlInfo(pid: 4201, role: role, subrole: "", isValueSettable: false, isEditable: false)
            XCTAssertEqual(
                gate.verifyTextInputTarget(focusedControl: info, expectedPID: 4201),
                .allowed,
                "Expected editable role \(role) to be allowed"
            )
        }

        // Accept custom editable control whose value is settable
        let customEditable = FocusedControlInfo(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: true, isEditable: true)
        XCTAssertEqual(gate.verifyTextInputTarget(focusedControl: customEditable, expectedPID: 4201), .allowed)
    }

    func testProbeFocusedControlElectronAncestorWalkAndPasswordSecurityInvariant() throws {
        let gate = ActionGate()

        // 1. Electron/Chromium ARIA combobox (e.g. Teams recipient box after Cmd+A):
        //    leaf is AXStaticText, ancestor is same-PID AXComboBox -> allowed!
        let electronComboChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXStaticText", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXComboBox", subrole: "", isValueSettable: false, isEditableAttr: nil)
        ]
        let comboResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(electronComboChain))
        XCTAssertTrue(comboResolved.isEditable)
        XCTAssertTrue(comboResolved.isValueSettable)
        XCTAssertNotEqual(comboResolved.subrole, kAXSecureTextFieldSubrole as String)
        XCTAssertEqual(gate.verifyTextInputTarget(focusedControl: comboResolved, expectedPID: 4201), .allowed)

        // 2. WebKit/Electron contenteditable div: leaf is AXGroup, ancestor has AXEditable == true -> allowed!
        let contentEditableChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: false, isEditableAttr: true)
        ]
        let ceResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(contentEditableChain))
        XCTAssertEqual(gate.verifyTextInputTarget(focusedControl: ceResolved, expectedPID: 4201), .allowed)

        // 3. Non-editable AXStaticText inside a read-only AXWebArea MUST remain blocked!
        let readOnlyWebTextChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXStaticText", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXWebArea", subrole: "", isValueSettable: false, isEditableAttr: false)
        ]
        let readOnlyResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(readOnlyWebTextChain))
        XCTAssertFalse(readOnlyResolved.isEditable)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: readOnlyResolved, expectedPID: 4201).blockReason,
            .noFocusedEditableControl
        )

        // 4. Cross-PID editable ancestor must NOT authorize leaf from another PID
        let crossPIDAncestorChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXStaticText", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 9999, role: "AXTextField", subrole: "", isValueSettable: true, isEditableAttr: true)
        ]
        let crossPIDResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(crossPIDAncestorChain))
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: crossPIDResolved, expectedPID: 4201).blockReason,
            .noFocusedEditableControl
        )

        // 5. Security invariant: ANY password node anywhere in the chain (even above an editable child)
        //    must hard-block with .securePasswordField!
        let nestedPasswordSubroleChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXStaticText", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXGroup", subrole: "", isValueSettable: true, isEditableAttr: true),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXTextField", subrole: kAXSecureTextFieldSubrole as String, isValueSettable: true, isEditableAttr: true)
        ]
        let pwdSubroleResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(nestedPasswordSubroleChain))
        XCTAssertEqual(pwdSubroleResolved.subrole, kAXSecureTextFieldSubrole as String)
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: pwdSubroleResolved, expectedPID: 4201).blockReason,
            .securePasswordField
        )

        let nestedPasswordRoleChain = [
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXStaticText", subrole: "", isValueSettable: false, isEditableAttr: false),
            ActionGate.FocusedAXChainNode(pid: 4201, role: "AXSecureTextField", subrole: "", isValueSettable: true, isEditableAttr: true)
        ]
        let pwdRoleResolved = try XCTUnwrap(ActionGate.resolveFocusedControlFromChain(nestedPasswordRoleChain))
        XCTAssertEqual(pwdRoleResolved.role, "AXSecureTextField")
        XCTAssertEqual(
            gate.verifyTextInputTarget(focusedControl: pwdRoleResolved, expectedPID: 4201).blockReason,
            .securePasswordField
        )
    }

    // MARK: - Top 1.4: L2 input tracking & atomic modifier/key/mouse release

    func testL2InputTrackerAtomicReleaseOnInterrupt() {
        let emitted = LockedBox<[InputReleaseEvent]>([])
        let tracker = L2InputTracker { ev in
            emitted.mutate { $0.append(ev) }
        }
        let gate = ActionGate(initialGeneration: 3, inputTracker: tracker)

        tracker.beginL2Commit()
        tracker.recordModifiersDown([.maskCommand, .maskShift])
        tracker.recordKeyDown(9) // 'v'
        tracker.recordMouseDown(.left, at: CGPoint(x: 220, y: 180))
        tracker.updateMousePosition(CGPoint(x: 410, y: 310), for: .left)

        XCTAssertTrue(tracker.isInL2Commit)
        XCTAssertTrue(tracker.hasHeldInputs)
        XCTAssertEqual(tracker.heldModifiers, [.command, .shift])
        XCTAssertEqual(tracker.heldKeys, [9])
        XCTAssertEqual(tracker.heldMouseButtons[.left], CGPoint(x: 410, y: 310))

        // Emergency stop must atomically release keys -> mouse buttons -> modifiers and advance generation
        let released = gate.triggerEmergencyStop(reason: "double_escape")
        XCTAssertEqual(gate.currentGeneration, 4)
        XCTAssertFalse(tracker.isInL2Commit)
        XCTAssertFalse(tracker.hasHeldInputs)
        XCTAssertEqual(released, emitted.value)
        XCTAssertEqual(released, [
            .keyUp(keyCode: 9),
            .mouseUp(button: .left, point: CGPoint(x: 410, y: 310)),
            .modifierUp(.command),
            .modifierUp(.shift)
        ])

        // Second release is idempotent and posts nothing
        XCTAssertTrue(tracker.releaseAllHeldInputsAtomically().isEmpty)
    }

    // MARK: - Top 1.5: Double-Escape state machine (400ms window) & InterruptGuard

    func testDoubleEscapeDetectorAndInterruptGuard() {
        let callbackCount = LockedBox(0)
        let detector = DoubleEscapeDetector(windowSeconds: 0.40) {
            callbackCount.mutate { $0 += 1 }
        }

        // Single Escape does not trigger
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.00))
        XCTAssertFalse(detector.isTriggered)

        // Intervening non-Escape key resets window
        XCTAssertFalse(detector.recordKeyDown(keyCode: 49, timestamp: 10.10))
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.20))
        XCTAssertFalse(detector.isTriggered)

        // Press outside 400ms window (>0.40s) resets baseline instead of triggering
        XCTAssertFalse(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 10.70))
        XCTAssertFalse(detector.isTriggered)

        // Press within 400ms window triggers emergency stop
        XCTAssertTrue(detector.recordKeyDown(keyCode: DoubleEscapeDetector.escapeKeyCode, timestamp: 11.05))
        XCTAssertTrue(detector.isTriggered)
        XCTAssertEqual(callbackCount.value, 1)

        // InterruptGuard immediately reacts to double-Esc even when cursor did not move
        let cursor = LockedBox(CGPoint(x: 300, y: 300))
        let guardWithEsc = InterruptGuard(
            threshold: 28.0,
            escapeDetector: detector,
            cursorProvider: { cursor.value }
        )
        XCTAssertTrue(guardWithEsc.checkInterrupted())
        XCTAssertTrue(guardWithEsc.interruptReason?.contains("Esc") == true)

        // Reset Esc -> mouse steal >28px triggers InterruptGuard
        detector.reset()
        let guardMouse = InterruptGuard(
            threshold: 28.0,
            escapeDetector: detector,
            cursorProvider: { cursor.value }
        )
        cursor.value = CGPoint(x: 310, y: 310) // ~14.1px <= 28px
        XCTAssertFalse(guardMouse.checkInterrupted())

        cursor.value = CGPoint(x: 330, y: 300) // 30px > 28px
        XCTAssertTrue(guardMouse.checkInterrupted())
        XCTAssertTrue(guardMouse.interruptReason?.contains("28px") == true)
    }

    // MARK: - Top 1.6: Short Unicode direct posting vs long/multiline clipboard paste & transient pasteboard markers

    func testTextInputStrategyUnicodeDirectVsClipboardAndTransientPasteboard() {
        // Short single-line mixed CJK + English + Emoji -> unicodeDirect without splitting surrogate pairs
        let mixed = "你好 Copilot Skydive 🚀✨ 测试 123"
        let strategy = DesktopActions.chooseTextInputStrategy(for: mixed)
        guard case .unicodeDirect(let chunks) = strategy else {
            return XCTFail("Expected unicodeDirect for short single-line mixed text, got \(strategy)")
        }
        XCTAssertFalse(chunks.isEmpty)
        for chunk in chunks {
            XCTAssertLessThanOrEqual(chunk.count, DesktopActions.unicodeChunkSize)
            if let last = chunk.last {
                XCTAssertFalse(
                    (0xD800...0xDBFF).contains(last),
                    "UTF-16 chunk must never end with a dangling high surrogate"
                )
            }
        }
        let reconstructed = String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.reduce(0) { $0 + $1.count })
        XCTAssertEqual(reconstructed, mixed)

        // Exact boundary 80 chars -> unicodeDirect
        let exact80 = String(repeating: "a", count: 80)
        if case .unicodeDirect(let c80) = DesktopActions.chooseTextInputStrategy(for: exact80) {
            XCTAssertEqual(c80.count, 4) // 80 / 20
        } else {
            XCTFail("80-char single-line text should use unicodeDirect")
        }

        // 81 chars -> clipboardPaste
        let over80 = String(repeating: "a", count: 81)
        XCTAssertEqual(DesktopActions.chooseTextInputStrategy(for: over80), .clipboardPaste)

        // Short multi-line text -> clipboardPaste
        XCTAssertEqual(DesktopActions.chooseTextInputStrategy(for: "line1\nline2"), .clipboardPaste)

        // Transient + AutoGenerated pasteboard markers are written and prior clipboard is restored
        // Use an isolated named pasteboard so `swift test` never pollutes the user's real macOS clipboard.
        let pb = DesktopActions.runOnMainSync {
            NSPasteboard(name: .init("skydive-test-\(UUID().uuidString)"))
        }
        defer {
            DesktopActions.runOnMainSync { pb.releaseGlobally() }
        }

        let sentinel = "skydive-original-clipboard-\(UUID().uuidString)"
        DesktopActions.setClipboardString(sentinel, markTransient: false, pasteboard: pb)
        var sawTransient = false
        var sawAutoGenerated = false
        var sawTempText: String?

        DesktopActions.withTemporaryClipboardString("long payload for paste", markTransient: true, pasteboard: pb) {
            DesktopActions.runOnMainSync {
                sawTempText = pb.string(forType: .string)
                let types = Set(pb.types ?? [])
                sawTransient = types.contains(DesktopActions.transientPasteboardType)
                sawAutoGenerated = types.contains(DesktopActions.autoGeneratedPasteboardType)
            }
        }

        XCTAssertEqual(sawTempText, "long payload for paste")
        XCTAssertTrue(sawTransient, "Clipboard paste fallback must tag org.nspasteboard.TransientType")
        XCTAssertTrue(sawAutoGenerated, "Clipboard paste fallback must tag org.nspasteboard.AutoGeneratedType")

        let restored = DesktopActions.runOnMainSync { pb.string(forType: .string) }
        XCTAssertEqual(restored, sentinel, "Original clipboard content must be restored after temporary paste")
    }

    // MARK: - Top 2.1: Electron/Teams AX 0.25s timeout, activation order, 60/120ms retries & cache hit

    func testElectronAXTimeoutActivationOrderRetryAndCacheHit() {
        XCTAssertEqual(AXInspector.defaultMessagingTimeout, 0.25, accuracy: 0.0001)
        XCTAssertEqual(ActionGate.messagingTimeout, 0.25, accuracy: 0.0001)
        XCTAssertEqual(AXInspector.electronMaterializationRetryDelaysMs, [60, 120])

        XCTAssertTrue(AXInspector.isElectronOrChromiumApp(bundleID: "com.microsoft.teams2", appName: "Microsoft Teams"))
        XCTAssertTrue(AXInspector.isElectronOrChromiumApp(bundleID: "com.microsoft.VSCode", appName: "Code"))
        XCTAssertTrue(AXInspector.isElectronOrChromiumApp(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack"))
        XCTAssertFalse(AXInspector.isElectronOrChromiumApp(bundleID: "com.apple.finder", appName: "Finder"))

        let inspector = AXInspector()
        let teamsPID: pid_t = 4201
        XCTAssertFalse(inspector.isEnhancedPID(teamsPID))

        // First access: sparse initially (2), materializes on 1st retry (60ms) -> 24 elements
        var setOrder: [String] = []
        var slept: [Int] = []
        var collectAttempt = 0
        let firstResult = inspector.activateAndCollectWithRetry(
            pid: teamsPID,
            setAttribute: { attr in setOrder.append(attr) },
            collectCount: {
                collectAttempt += 1
                return collectAttempt == 1 ? 2 : 24
            },
            sleepMs: { ms in slept.append(ms) }
        )

        XCTAssertFalse(firstResult.wasCached)
        XCTAssertEqual(firstResult.setAttributeOrder, ["AXManualAccessibility", "AXEnhancedUserInterface"])
        XCTAssertEqual(setOrder, ["AXManualAccessibility", "AXEnhancedUserInterface"])
        XCTAssertEqual(firstResult.retryDelaysMs, [60])
        XCTAssertEqual(slept, [60])
        XCTAssertEqual(firstResult.finalElementCount, 24)
        XCTAssertTrue(inspector.isEnhancedPID(teamsPID))

        // Subsequent access for cached PID: zero attribute writes & zero sleep waits
        var secondSetOrder: [String] = []
        var secondSlept: [Int] = []
        let secondResult = inspector.activateAndCollectWithRetry(
            pid: teamsPID,
            setAttribute: { attr in secondSetOrder.append(attr) },
            collectCount: { 24 },
            sleepMs: { ms in secondSlept.append(ms) }
        )
        XCTAssertTrue(secondResult.wasCached)
        XCTAssertTrue(secondSetOrder.isEmpty)
        XCTAssertTrue(secondSlept.isEmpty)
        XCTAssertEqual(secondResult.retryDelaysMs, [])

        // Another uncached Electron PID that stays sparse -> bounded retries strictly [60, 120]
        var sparseSlept: [Int] = []
        let sparseResult = inspector.activateAndCollectWithRetry(
            pid: 4202,
            setAttribute: { _ in },
            collectCount: { 1 },
            sleepMs: { ms in sparseSlept.append(ms) }
        )
        XCTAssertFalse(sparseResult.wasCached)
        XCTAssertEqual(sparseResult.retryDelaysMs, [60, 120])
        XCTAssertEqual(sparseSlept, [60, 120])
    }

    // MARK: - Top 2.2: Cross-Space window merge & elementOrDeepest smallest-area leaf DFS

    func testCrossSpaceWindowMergeAndDeepestLeafSelection() {
        // Cross-Space scenario: kAXWindowsAttribute returns empty, while main/focused/focusedElement windows exist
        let merged = AXInspector.mergeCrossSpaceWindows(
            axWindows: [String](),
            mainWindow: "win-main",
            focusedWindow: "win-main", // duplicate of mainWindow
            focusedElementWindow: "win-popup",
            isEqual: ==
        )
        XCTAssertEqual(merged, ["win-main", "win-popup"])

        // When kAXWindowsAttribute is populated, duplicates across attributes are stripped in discovery order
        let mergedWithList = AXInspector.mergeCrossSpaceWindows(
            axWindows: ["win-1", "win-2"],
            mainWindow: "win-2",
            focusedWindow: "win-3",
            focusedElementWindow: "win-1",
            isEqual: ==
        )
        XCTAssertEqual(mergedWithList, ["win-1", "win-2", "win-3"])

        // Deepest leaf selection picks the smallest-area leaf containing target point
        let bigOverlay = AXHitNode(id: "overlay", role: "AXGroup", frame: CGRect(x: 100, y: 100, width: 600, height: 400))
        let sendBtn = AXHitNode(id: "btn-send", role: "AXButton", label: "Send", frame: CGRect(x: 240, y: 210, width: 64, height: 28))
        let innerPanel = AXHitNode(
            id: "panel",
            role: "AXGroup",
            frame: CGRect(x: 200, y: 180, width: 300, height: 120),
            children: [sendBtn]
        )
        let root = AXHitNode(
            id: "window",
            role: "AXWindow",
            frame: CGRect(x: 0, y: 0, width: 1280, height: 800),
            children: [bigOverlay, innerPanel]
        )

        let hit = AXInspector.selectDeepestLeaf(root: root, at: CGPoint(x: 260, y: 222))
        XCTAssertEqual(hit.node.id, "btn-send")
        XCTAssertEqual(hit.node.role, "AXButton")

        // Verify DFS node cap (default 3000) stops traversal cleanly
        XCTAssertEqual(AXInspector.deepestHitMaxNodes, 3000)
        var manyChildren: [AXHitNode] = []
        for idx in 0..<40 {
            manyChildren.append(
                AXHitNode(id: "leaf-\(idx)", role: "AXButton", frame: CGRect(x: 10, y: 10, width: CGFloat(100 - idx), height: 40))
            )
        }
        let wideRoot = AXHitNode(id: "root", role: "AXWindow", frame: CGRect(x: 0, y: 0, width: 400, height: 400), children: manyChildren)
        // With maxNodes=6 (root + 5 children: leaf-0..leaf-4), smallest among first 5 is leaf-4
        let cappedHit = AXInspector.selectDeepestLeaf(root: wideRoot, at: CGPoint(x: 20, y: 20), maxNodes: 6)
        XCTAssertEqual(cappedHit.node.id, "leaf-4")
        XCTAssertEqual(cappedHit.visitedNodes, 6)
    }

    // MARK: - Top 2.3: speechStarted onset snapshot prevents mouse/focus drift

    @MainActor
    func testSpeechStartedCapturesOnsetAppPIDAndPrewarmedFrame() async throws {
        let state = AppState()
        let transport = GateTestRealtimeTransport()
        let gate = ActionGate(initialGeneration: 20)
        let activeApp = LockedBox(AppIdentity(name: "Microsoft Teams", bundleID: "com.microsoft.teams2", pid: 4201))
        let captureCalls = LockedBox<[Int]>([])

        let session = AgentSession(
            state: state,
            config: EnvConfig(values: ["SKYDIVE_BACKEND": "voicelive"]),
            realtime: transport,
            telemetry: TelemetryLogger(enabledOverride: false),
            actionGate: gate,
            captureFrameWithWidthHook: { _, width in
                captureCalls.mutate { $0.append(width) }
                let app = activeApp.value
                return makeTestFrame(generation: gate.currentGeneration, activeAppPID: app.pid, imageWidth: width)
            },
            frontmostAppProvider: { activeApp.value }
        )

        // Speech starts while user is focused on Microsoft Teams (pid 4201)
        session.dispatchEventForTesting(.speechStarted)
        try? await Task.sleep(nanoseconds: 80_000_000)

        // Verify onset snapshot immediately locked Teams PID & prewarmed frame
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetAppPID, 4201)
        XCTAssertEqual(session.speechOnsetSnapshot?.onsetBundleID, "com.microsoft.teams2")
        XCTAssertNotNil(session.speechOnsetSnapshot?.prewarmedFrame)

        // User moves mouse / switches to Safari while still speaking
        activeApp.value = AppIdentity(name: "Safari", bundleID: "com.apple.Safari", pid: 5102)

        // Speech stops -> turn must keep Teams (onsetAppPID=4201) as default target context
        session.dispatchEventForTesting(.speechStopped)
        try? await Task.sleep(nanoseconds: 120_000_000)

        XCTAssertEqual(session.turnDefaultTargetApp?.pid, 4201)
        XCTAssertEqual(session.turnDefaultTargetApp?.bundleID, "com.microsoft.teams2")

        let attachments = await transport.screenAttachments
        XCTAssertEqual(attachments.count, 1)
        let caption = attachments[0].caption
        XCTAssertTrue(caption.contains("Microsoft Teams"), "Voice attachment caption must preserve speech-onset app")
        XCTAssertTrue(caption.contains("Cmd+4"), "Voice attachment caption must inject Teams shortcuts")
        XCTAssertFalse(caption.contains("Safari"), "Voice attachment caption must not drift to post-speech app")
    }

    // MARK: - Top 3.1: Dynamic App shortcut context injection & anti-duplicate-click rule

    func testDynamicAppShortcutInjectionAndAntiDuplicateClickRule() throws {
        // Microsoft Teams by bundleID
        let teamsCtx = try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.microsoft.teams2", appName: "Microsoft Teams"))
        XCTAssertTrue(teamsCtx.contains("Cmd+1"))
        XCTAssertTrue(teamsCtx.contains("Cmd+2"))
        XCTAssertTrue(teamsCtx.contains("Cmd+4"))
        XCTAssertTrue(teamsCtx.contains("Cmd+E"))

        // Browsers: Chrome, Safari, Edge
        for (bid, name) in [
            ("com.google.Chrome", "Google Chrome"),
            ("com.apple.Safari", "Safari"),
            ("com.microsoft.edgemac", "Microsoft Edge")
        ] {
            let ctx = try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: bid, appName: name))
            XCTAssertTrue(ctx.contains("Cmd+L"), "\(name) must include Cmd+L")
            XCTAssertTrue(ctx.contains("Cmd+T"), "\(name) must include Cmd+T")
            XCTAssertTrue(ctx.contains("Cmd+F"), "\(name) must include Cmd+F")
        }

        // Slack, Mail, Outlook, Finder, VS Code, Terminal
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack")).contains("Cmd+K"))
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.apple.mail", appName: "Mail")).contains("Cmd+N"))
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.microsoft.Outlook", appName: "Microsoft Outlook")).contains("Cmd+2"))
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.apple.finder", appName: "Finder")).contains("Cmd+Shift+G"))
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.microsoft.VSCode", appName: "Code")).contains("Cmd+Shift+P"))
        XCTAssertTrue(try XCTUnwrap(ToolSchemas.shortcutContext(bundleID: "com.apple.Terminal", appName: "Terminal")).contains("Cmd+K"))

        // Name-only fallback works when bundleID is empty
        XCTAssertEqual(ToolSchemas.shortcutProfile(bundleID: "", appName: "Microsoft Teams")?.appDisplayName, "Microsoft Teams")

        // System prompt injects frontmost app shortcuts AND anti-duplicate-click rule
        let prompt = ToolSchemas.systemPrompt(frontmostBundleID: "com.microsoft.teams2", frontmostAppName: "Microsoft Teams")
        XCTAssertTrue(prompt.contains("Cmd+4"))
        XCTAssertTrue(prompt.contains("Anti-duplicate-click rule"))
        XCTAssertTrue(prompt.contains("NEVER repeat a click merely because a UI transition animation"))

        // RealtimeClient session.update payload embeds dynamic shortcut prompt
        let payload = RealtimeClient.makeSessionUpdatePayload(
            config: EnvConfig.shared,
            isVoiceLive: true,
            frontmostBundleID: "com.tinyspeck.slackmacgap",
            frontmostAppName: "Slack"
        )
        let sessionObj = payload["session"] as? [String: Any]
        let instructions = sessionObj?["instructions"] as? String ?? ""
        XCTAssertTrue(instructions.contains("Cmd+K"))
        XCTAssertTrue(instructions.contains("Anti-duplicate-click rule"))
    }

    // MARK: - Top 3.2: 1600px high-detail capture resolution

    func testHighDetail1600pxCaptureParameters() {
        XCTAssertEqual(ScreenCaptureManager.defaultMaxWidth, 1024)
        XCTAssertEqual(ScreenCaptureManager.highDetailMaxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.standard.maxWidth, 1024)
        XCTAssertEqual(CaptureQualityMode.standard.jpegQuality, 0.65, accuracy: 0.0001)
        XCTAssertEqual(CaptureQualityMode.highDetail.maxWidth, 1600)
        XCTAssertEqual(CaptureQualityMode.highDetail.jpegQuality, 0.82, accuracy: 0.0001)

        // Retina 2x 1728x1117 display -> 3456x2234 backing pixels -> downscaled to 1600px wide
        let retina1600 = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1728,
            logicalHeight: 1117,
            backingScale: 2.0,
            targetMaxWidth: ScreenCaptureManager.highDetailMaxWidth
        )
        XCTAssertEqual(retina1600.width, 1600)
        XCTAssertEqual(retina1600.height, Int((1600.0 * 1117.0 / 1728.0).rounded()))

        // 1x 1440x900 display must NOT upscale beyond native pixels
        let nonRetina = ScreenCaptureManager.computeCapturePixelSize(
            logicalWidth: 1440,
            logicalHeight: 900,
            backingScale: 1.0,
            targetMaxWidth: 1600
        )
        XCTAssertEqual(nonRetina.width, 1440)
        XCTAssertEqual(nonRetina.height, 900)

        // Logical-point <-> image-pixel mapping round-trip on multi-display offset origin
        let geom = DisplayGeometry(
            displayID: 2,
            originX: 1728,
            originY: 0,
            screenWidth: 1920,
            screenHeight: 1080,
            imageWidth: 1600,
            imageHeight: 900,
            backingScaleFactor: 2.0
        )
        let screenPt = geom.toScreen(imgX: 800, imgY: 450)
        XCTAssertEqual(screenPt.x, 1728 + 960, accuracy: 0.5)
        XCTAssertEqual(screenPt.y, 540, accuracy: 0.5)
        let backPixel = geom.toImage(screenX: screenPt.x, screenY: screenPt.y)
        XCTAssertEqual(backPixel.x, 800, accuracy: 0.5)
        XCTAssertEqual(backPixel.y, 450, accuracy: 0.5)
        let backingPx = geom.toBackingPixels(screenX: screenPt.x, screenY: screenPt.y)
        XCTAssertEqual(backingPx.x, 1920, accuracy: 0.5)
        XCTAssertEqual(backingPx.y, 1080, accuracy: 0.5)
        let backScreen = geom.backingToScreen(pixelX: backingPx.x, pixelY: backingPx.y)
        XCTAssertEqual(backScreen.x, screenPt.x, accuracy: 0.5)
        XCTAssertEqual(backScreen.y, screenPt.y, accuracy: 0.5)
    }

    // MARK: - Double-space automatic period substitution guard

    func testPeriodSubstitutionGuardPreservesConsecutiveSpacesViaClipboardPaste() {
        // Single spaces never trigger the guard and remain on the zero-clipboard unicodeDirect fast path.
        XCTAssertFalse(DesktopActions.periodSubstitutionGuard(for: "hello world", automaticPeriodSubstitutionEnabled: true))
        if case .unicodeDirect = DesktopActions.chooseTextInputStrategy(for: "hello world", automaticPeriodSubstitutionEnabled: true) {
            // expected
        } else {
            XCTFail("Single-space short text must keep unicodeDirect strategy")
        }

        // Consecutive spaces ("  ") trigger the guard when macOS period substitution is enabled -> clipboardPaste preserves verbatim.
        XCTAssertTrue(DesktopActions.periodSubstitutionGuard(for: "hello  world", automaticPeriodSubstitutionEnabled: true))
        XCTAssertTrue(DesktopActions.periodSubstitutionGuard(for: "  indented", automaticPeriodSubstitutionEnabled: true))
        XCTAssertEqual(
            DesktopActions.chooseTextInputStrategy(for: "hello  world", automaticPeriodSubstitutionEnabled: true),
            .clipboardPaste
        )

        // When automatic period substitution is explicitly disabled, consecutive spaces stay on unicodeDirect without loss.
        XCTAssertFalse(DesktopActions.periodSubstitutionGuard(for: "hello  world", automaticPeriodSubstitutionEnabled: false))
        guard case .unicodeDirect(let chunks) = DesktopActions.chooseTextInputStrategy(
            for: "hello  world",
            automaticPeriodSubstitutionEnabled: false
        ) else {
            return XCTFail("Expected unicodeDirect when automaticPeriodSubstitutionEnabled is false")
        }
        let reconstructed = String(utf16CodeUnits: chunks.flatMap { $0 }, count: chunks.reduce(0) { $0 + $1.count })
        XCTAssertEqual(reconstructed, "hello  world")
    }
}
