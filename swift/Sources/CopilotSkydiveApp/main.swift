import AppKit
import CopilotSkydive
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private let vfsMemory = VFSMemoryStore()
    private var transport: ResponsesVoiceDirectTransport!
    private var session: DesktopSession!
    private var composerPanel: ComposerPanelController!
    private var canvasPanel: DesktopCanvasPanelController!
    private var agentCursorPanel: AgentCursorPanelController!
    private var menuBar: MenuBarController!
    private var notesWindow: NotesWindowController!
    private var permissionsWindow: PermissionsWindowController!

    private var demoVariant: String?

    init(demoVariant: String?) {
        self.demoVariant = demoVariant
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(AppLifecycle.activationPolicy)
        ExternalAppTracker.shared.startObserving()

        transport = ResponsesVoiceDirectTransport(config: .shared, telemetry: .shared, vfsMemory: vfsMemory)
        session = DesktopSession(state: state, config: .shared, realtime: transport, vfsMemory: vfsMemory)
        composerPanel = ComposerPanelController(state: state)
        canvasPanel = DesktopCanvasPanelController(state: state)
        agentCursorPanel = AgentCursorPanelController(state: state)
        notesWindow = NotesWindowController(state: state, vfsMemory: vfsMemory)
        permissionsWindow = PermissionsWindowController(state: state)

        // Wire callbacks between UI panels and single-process AgentSession
        state.onToggleVoice = { [weak self] in
            guard let self else { return }
            self.composerPanel.show()
            self.canvasPanel.alignToActiveScreen()
            self.session.toggleListening()
        }
        state.onToggleMute = { [weak self] in
            self?.session.toggleMute()
        }
        state.onInterrupt = { [weak self] in
            self?.session.interrupt()
        }
        state.onStopAll = { [weak self] in
            self?.session.stopAll()
        }
        state.onSubmitText = { [weak self] text in
            self?.session.submitTextPrompt(text)
        }
        state.onFocusText = { [weak self] in
            guard let self else { return }
            self.composerPanel.focusTextInput()
            self.canvasPanel.alignToActiveScreen()
        }
        state.onReleaseFocus = { [weak self] in
            self?.composerPanel.releaseFocusAndRestoreExternalApp()
        }
        state.onDismissOverlay = { [weak self] in
            guard let self else { return }
            if self.state.isVoiceActive {
                self.session.stopVoiceSession()
            }
            self.composerPanel.hide()
        }
        state.onOpenNotes = { [weak self] in
            self?.notesWindow.show()
        }
        state.onOpenPermissions = { [weak self] in
            self?.permissionsWindow.show()
        }
        state.onQuit = { [weak self] in
            self?.session.shutdown()
            NSApp.terminate(nil)
        }

        menuBar = MenuBarController(
            state: state,
            onToggleComposer: { [weak self] in
                guard let self else { return }
                self.composerPanel.toggleVisibility()
                if self.composerPanel.isPanelVisible {
                    self.canvasPanel.alignToActiveScreen()
                }
            },
            onFocusText: { [weak self] in
                guard let self else { return }
                self.composerPanel.focusTextInput()
                self.canvasPanel.alignToActiveScreen()
            }
        )

        composerPanel.show()
        canvasPanel.show()

        if let variant = demoVariant {
            state.applyDemoState(variant: variant)
            Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.state.isDemoMode else { return }
                    let t = CFAbsoluteTimeGetCurrent()
                    let wave = Float(0.32 + 0.24 * sin(t * 2.8) + 0.12 * cos(t * 5.3))
                    let rms = max(0.05, min(0.95, wave))
                    self.state.audioMeter.update(rms: rms, peak: min(1.0, rms * 1.3))
                }
            }
        } else {
            state.refreshPermissions()
            if let session = self.session, let transport = self.transport {
                Task {
                    async let authPrewarm: Void = session.prewarmAuth()
                    async let http2Prewarm: Void = transport.prewarmResponsesConnection()
                    _ = await (authPrewarm, http2Prewarm)
                }
            }
            if state.permissions.screenRecording {
                ScreenCaptureManager.shared.warmUp()
            }
            if !state.permissions.screenRecording || !state.permissions.accessibility {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    self?.permissionsWindow.show()
                }
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if let composerPanel {
            AppLifecycle.handleDockReopen(state: state, composerPanel: composerPanel)
            canvasPanel?.alignToActiveScreen()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.shutdown()
    }
}

// MARK: - Process entry point

private func parseDemoVariant(from args: [String]) -> String? {
    if let idx = args.firstIndex(of: "--demo-ui") {
        let next = idx + 1
        if next < args.count && !args[next].hasPrefix("-") {
            return args[next]
        }
        return "full"
    }
    return nil
}

let args = CommandLine.arguments
let demoVariant = parseDemoVariant(from: args)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(demoVariant: demoVariant)
    app.delegate = delegate
    app.run()
}
