import CoreGraphics
import Foundation

/// Consolidated desktop OS / test-double dependency bag injected into `AgentSession`.
/// Production uses `.live` (all closures `nil`, dispatching directly to native macOS APIs);
/// unit tests override only the specific OS boundaries they want to control deterministically.
public struct DesktopEnvironment: Sendable {
    public static let live = DesktopEnvironment()

    public var captureFrame: (@Sendable (Bool) async -> CapturedFrame?)?
    public var captureFrameWithWidth: (@Sendable (Bool, Int) async -> CapturedFrame?)?
    public var frontmostAppProvider: (@Sendable () -> AppIdentity)?
    public var testTool: (@Sendable (String, [String: Any]) async -> [String: Any]?)?
    public var micPermission: (@Sendable () async -> Bool)?
    public var audioStart: (@Sendable () throws -> Void)?
    public var dockCheck: (@Sendable (CGPoint) -> Bool)?
    public var clickAction: (@Sendable (CGPoint, String, Int, [String]) async -> Void)?
    public var moveAction: (@Sendable (CGPoint) async -> Void)?
    public var moveActionWithSpeed: (@Sendable (CGPoint, Double?) async -> Void)?
    public var readClipboard: (@Sendable () -> String?)?
    public var writeClipboard: (@Sendable (String) -> Void)?
    public var focusWindow: (@Sendable (String, String?, Int?) async -> Result<(app: String, title: String, pid: pid_t), NSError>)?
    public var frontmostApp: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))?
    public var frontmostWindowTitle: (@Sendable (pid_t) -> String?)?
    public var activeWindow: (@Sendable (pid_t) -> CGRect?)?
    public var openApp: (@Sendable (String) async -> Result<String, NSError>)?
    public var runningBrowsers: (@Sendable () -> [String])?
    public var listWindows: (@Sendable () -> [WindowEntry])?
    public var textAction: (@Sendable (String) async -> (ok: Bool, error: String?))?
    public var pressKeysAction: (@Sendable (String, Int) async -> Bool)?
    public var scrollAction: (@Sendable (CGPoint?, Int, Int) async -> Void)?
    public var lumaChanged: (@Sendable () async -> Bool)?
    public var interruptCheck: (@Sendable () -> String?)?
    public var ensureExternalFocus: (@Sendable () async -> Bool)?
    public var postActionSleep: (@Sendable (UInt64) async -> Void)?
    public var speculativeAppActivate: (@Sendable (String) -> AppIdentity?)?
    public var symbolicShortcut: (@Sendable (String) async -> (ok: Bool, detail: String))?
    public var holdInput: (@Sendable (String, CGPoint?) async -> (ok: Bool, detail: String))?
    public var releaseInput: (@Sendable (String) async -> (ok: Bool, releasedCount: Int, detail: String))?
    public var heldInputsSnapshot: (@Sendable () -> [String])?
    public var isSpotlightVisible: (@Sendable () -> Bool)?
    public var streamThumbnail: (@Sendable () -> [UInt8]?)?

    public init(
        captureFrame: (@Sendable (Bool) async -> CapturedFrame?)? = nil,
        captureFrameWithWidth: (@Sendable (Bool, Int) async -> CapturedFrame?)? = nil,
        frontmostAppProvider: (@Sendable () -> AppIdentity)? = nil,
        testTool: (@Sendable (String, [String: Any]) async -> [String: Any]?)? = nil,
        micPermission: (@Sendable () async -> Bool)? = nil,
        audioStart: (@Sendable () throws -> Void)? = nil,
        dockCheck: (@Sendable (CGPoint) -> Bool)? = nil,
        clickAction: (@Sendable (CGPoint, String, Int, [String]) async -> Void)? = nil,
        moveAction: (@Sendable (CGPoint) async -> Void)? = nil,
        moveActionWithSpeed: (@Sendable (CGPoint, Double?) async -> Void)? = nil,
        readClipboard: (@Sendable () -> String?)? = nil,
        writeClipboard: (@Sendable (String) -> Void)? = nil,
        focusWindow: (@Sendable (String, String?, Int?) async -> Result<(app: String, title: String, pid: pid_t), NSError>)? = nil,
        frontmostApp: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))? = nil,
        frontmostWindowTitle: (@Sendable (pid_t) -> String?)? = nil,
        activeWindow: (@Sendable (pid_t) -> CGRect?)? = nil,
        openApp: (@Sendable (String) async -> Result<String, NSError>)? = nil,
        runningBrowsers: (@Sendable () -> [String])? = nil,
        listWindows: (@Sendable () -> [WindowEntry])? = nil,
        textAction: (@Sendable (String) async -> (ok: Bool, error: String?))? = nil,
        pressKeysAction: (@Sendable (String, Int) async -> Bool)? = nil,
        scrollAction: (@Sendable (CGPoint?, Int, Int) async -> Void)? = nil,
        lumaChanged: (@Sendable () async -> Bool)? = nil,
        interruptCheck: (@Sendable () -> String?)? = nil,
        ensureExternalFocus: (@Sendable () async -> Bool)? = nil,
        postActionSleep: (@Sendable (UInt64) async -> Void)? = nil,
        speculativeAppActivate: (@Sendable (String) -> AppIdentity?)? = nil,
        symbolicShortcut: (@Sendable (String) async -> (ok: Bool, detail: String))? = nil,
        holdInput: (@Sendable (String, CGPoint?) async -> (ok: Bool, detail: String))? = nil,
        releaseInput: (@Sendable (String) async -> (ok: Bool, releasedCount: Int, detail: String))? = nil,
        heldInputsSnapshot: (@Sendable () -> [String])? = nil,
        isSpotlightVisible: (@Sendable () -> Bool)? = nil,
        streamThumbnail: (@Sendable () -> [UInt8]?)? = nil
    ) {
        self.captureFrame = captureFrame
        self.captureFrameWithWidth = captureFrameWithWidth
        self.frontmostAppProvider = frontmostAppProvider
        self.testTool = testTool
        self.micPermission = micPermission
        self.audioStart = audioStart
        self.dockCheck = dockCheck
        self.clickAction = clickAction
        self.moveAction = moveAction
        self.moveActionWithSpeed = moveActionWithSpeed
        self.readClipboard = readClipboard
        self.writeClipboard = writeClipboard
        self.focusWindow = focusWindow
        self.frontmostApp = frontmostApp
        self.frontmostWindowTitle = frontmostWindowTitle
        self.activeWindow = activeWindow
        self.openApp = openApp
        self.runningBrowsers = runningBrowsers
        self.listWindows = listWindows
        self.textAction = textAction
        self.pressKeysAction = pressKeysAction
        self.scrollAction = scrollAction
        self.lumaChanged = lumaChanged
        self.interruptCheck = interruptCheck
        self.ensureExternalFocus = ensureExternalFocus
        self.postActionSleep = postActionSleep
        self.speculativeAppActivate = speculativeAppActivate
        self.symbolicShortcut = symbolicShortcut
        self.holdInput = holdInput
        self.releaseInput = releaseInput
        self.heldInputsSnapshot = heldInputsSnapshot
        self.isSpotlightVisible = isSpotlightVisible
        self.streamThumbnail = streamThumbnail
    }
}
