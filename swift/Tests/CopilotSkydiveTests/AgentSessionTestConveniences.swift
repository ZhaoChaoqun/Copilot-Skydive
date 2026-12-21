import CoreGraphics
import Foundation
@testable import CopilotSkydive

extension AgentSession {
    /// Test-only convenience initializer forwarding individual override closures into `DesktopEnvironment`.
    @MainActor
    convenience init(
        state: AppState,
        config: EnvConfig = .shared,
        realtime: RealtimeTransport? = nil,
        audio: AudioCaptureEngine? = nil,
        telemetry: TelemetryLogger = .shared,
        vfsMemory: VFSMemoryStore? = nil,
        actionGate: ActionGate = .shared,
        screenHistory: ScreenHistoryArchive? = nil,
        captureFrameHook: (@Sendable (Bool) async -> CapturedFrame?)? = nil,
        captureFrameWithWidthHook: (@Sendable (Bool, Int) async -> CapturedFrame?)? = nil,
        frontmostAppProvider: (@Sendable () -> AppIdentity)? = nil,
        testToolHook: (@Sendable (String, [String: Any]) async -> [String: Any]?)? = nil,
        micPermissionHook: (@Sendable () async -> Bool)? = nil,
        audioStartHook: (@Sendable () throws -> Void)? = nil,
        dockCheckHook: (@Sendable (CGPoint) -> Bool)? = nil,
        clickActionHook: (@Sendable (CGPoint, String, Int, [String]) async -> Void)? = nil,
        hoverActionHook: (@Sendable (CGPoint) async -> Void)? = nil,
        readClipboardHook: (@Sendable () -> String?)? = nil,
        writeClipboardHook: (@Sendable (String) -> Void)? = nil,
        focusWindowHook: (@Sendable (String, String?, Int?) async -> Result<(app: String, title: String, pid: pid_t), NSError>)? = nil,
        frontmostAppHook: (@Sendable () -> (name: String, bundleID: String, pid: pid_t))? = nil,
        frontmostWindowTitleHook: (@Sendable (pid_t) -> String?)? = nil,
        activeWindowHook: (@Sendable (pid_t) -> CGRect?)? = nil,
        openAppHook: (@Sendable (String) async -> Result<String, NSError>)? = nil,
        runningBrowsersHook: (@Sendable () -> [String])? = nil,
        listWindowsHook: (@Sendable () -> [WindowEntry])? = nil,
        typeTextActionHook: (@Sendable (String, Bool) async -> Bool)? = nil,
        pressKeysActionHook: (@Sendable (String, Int) async -> Bool)? = nil,
        scrollActionHook: (@Sendable (CGPoint?, Int, Int) async -> Void)? = nil,
        lumaChangedHook: (@Sendable () async -> Bool)? = nil,
        interruptCheckHook: (@Sendable () -> String?)? = nil,
        ensureExternalFocusHook: (@Sendable () async -> Bool)? = nil,
        postActionSleepHook: (@Sendable (UInt64) async -> Void)? = nil,
        speculativeAppActivateHook: (@Sendable (String) -> AppIdentity?)? = nil,
        maxToolSteps: Int = AgentSession.defaultMaxToolSteps
    ) {
        self.init(
            state: state,
            config: config,
            realtime: realtime,
            audio: audio,
            telemetry: telemetry,
            vfsMemory: vfsMemory,
            actionGate: actionGate,
            screenHistory: screenHistory,
            environment: DesktopEnvironment(
                captureFrame: captureFrameHook,
                captureFrameWithWidth: captureFrameWithWidthHook,
                frontmostAppProvider: frontmostAppProvider,
                testTool: testToolHook,
                micPermission: micPermissionHook,
                audioStart: audioStartHook,
                dockCheck: dockCheckHook,
                clickAction: clickActionHook,
                hoverAction: hoverActionHook,
                readClipboard: readClipboardHook,
                writeClipboard: writeClipboardHook,
                focusWindow: focusWindowHook,
                frontmostApp: frontmostAppHook,
                frontmostWindowTitle: frontmostWindowTitleHook,
                activeWindow: activeWindowHook,
                openApp: openAppHook,
                runningBrowsers: runningBrowsersHook,
                listWindows: listWindowsHook,
                typeTextAction: typeTextActionHook,
                pressKeysAction: pressKeysActionHook,
                scrollAction: scrollActionHook,
                lumaChanged: lumaChangedHook,
                interruptCheck: interruptCheckHook,
                ensureExternalFocus: ensureExternalFocusHook,
                postActionSleep: postActionSleepHook,
                speculativeAppActivate: speculativeAppActivateHook
            ),
            maxToolSteps: maxToolSteps
        )
    }
}
