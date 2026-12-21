import AppKit
import Foundation

public enum AppLifecycle {
    /// Regular activation policy so Copilot Skydive appears in the macOS Dock (matching native ChatGPT Skydive),
    /// while non-activating floating panels + `ExternalAppTracker` keep focus on the user's active external app.
    public static let activationPolicy: NSApplication.ActivationPolicy = .regular

    @MainActor
    public static func handleDockReopen(state: AppState, composerPanel: ComposerPanelController) {
        if !composerPanel.isPanelVisible {
            composerPanel.show()
        } else if !state.isExpanded {
            state.isExpanded = true
            composerPanel.show()
        } else {
            composerPanel.show()
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var session: AgentSession!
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
        // Show in the macOS Dock (like native ChatGPT Skydive) while keeping floating overlays non-activating
        NSApp.setActivationPolicy(AppLifecycle.activationPolicy)
        ExternalAppTracker.shared.startObserving()

        session = AgentSession(state: state)
        composerPanel = ComposerPanelController(state: state)
        canvasPanel = DesktopCanvasPanelController(state: state)
        agentCursorPanel = AgentCursorPanelController(state: state)
        notesWindow = NotesWindowController(state: state)
        permissionsWindow = PermissionsWindowController(state: state)

        // Wire callbacks between UI panels and single-process AgentSession
        state.onToggleVoice = { [weak self] in
            guard let self else { return }
            self.composerPanel.show()
            self.session.toggleListening()
        }
        state.onToggleMute = { [weak self] in
            self?.session.toggleMute()
        }
        state.onInterrupt = { [weak self] in
            self?.session.interrupt()
        }
        state.onSubmitText = { [weak self] text in
            self?.session.submitTextPrompt(text)
        }
        state.onFocusText = { [weak self] in
            self?.composerPanel.focusTextInput()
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
                self?.composerPanel.toggleVisibility()
            },
            onFocusText: { [weak self] in
                self?.composerPanel.focusTextInput()
            }
        )

        composerPanel.show()
        canvasPanel.show()
        agentCursorPanel.show()

        if let variant = demoVariant {
            state.applyDemoState(variant: variant)
            // Also animate gentle breathing audio level in demo mode so Metal shader shines
            Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, self.state.isDemoMode else { return }
                    let t = CFAbsoluteTimeGetCurrent()
                    let wave = Float(0.32 + 0.24 * sin(t * 2.8) + 0.12 * cos(t * 5.3))
                    self.state.audioRMS = max(0.05, min(0.95, wave))
                    self.state.audioPeak = min(1.0, self.state.audioRMS * 1.3)
                }
            }
        } else {
            state.refreshPermissions()
            // Warm up ScreenCaptureKit hot stream if Screen Recording is already granted
            if state.permissions.screenRecording {
                ScreenCaptureManager.shared.warmUp()
            }
            // Surface permissions guide on first run if core permissions are missing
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
