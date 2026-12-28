import AppKit
import CopilotSkydive
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private let vfsMemory: VFSMemoryStore
    private let isQAMode: Bool
    private let qaIsolatedVFSDirectory: URL?
    private let launchContext: PermissionRelauncher.LaunchContext
    private var transport: ResponsesVoiceDirectTransport!
    private var session: DesktopSession!
    private var composerPanel: ComposerPanelController!
    private var canvasPanel: DesktopCanvasPanelController!
    private var agentCursorPanel: AgentCursorPanelController!
    private var menuBar: MenuBarController!
    private var notesWindow: NotesWindowController!
    private var onboardingCoordinator: PermissionOnboardingCoordinator!
    private var permissionsWindow: PermissionsWindowController!
    private var qaFixtureBridge: QAAudioFixtureBridge?

    private var demoVariant: String?
    private let qaFixtureConfig: QAAudioFixtureConfiguration?
    private let qaSandboxMode: Bool

    init(
        demoVariant: String?,
        qaFixtureConfig: QAAudioFixtureConfiguration?,
        qaSandboxMode: Bool,
        launchContext: PermissionRelauncher.LaunchContext
    ) {
        self.demoVariant = demoVariant
        self.qaFixtureConfig = qaFixtureConfig
        self.qaSandboxMode = qaSandboxMode
        self.launchContext = launchContext
        let qaActive = (qaFixtureConfig != nil) || qaSandboxMode
        self.isQAMode = qaActive
        if qaActive {
            let isolatedDir = QAAudioFixtureConfiguration.makeIsolatedVFSDirectory()
            try? FileManager.default.createDirectory(at: isolatedDir, withIntermediateDirectories: true)
            self.qaIsolatedVFSDirectory = isolatedDir
            self.vfsMemory = VFSMemoryStore(rootDirectory: isolatedDir)
        } else {
            self.qaIsolatedVFSDirectory = nil
            self.vfsMemory = VFSMemoryStore()
        }
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !isQAMode && demoVariant == nil {
            if !PermissionRelauncher.enforceSingleInstance() {
                NSApp.terminate(nil)
                return
            }
        }

        NSApp.setActivationPolicy(AppLifecycle.activationPolicy)
        ExternalAppTracker.shared.startObserving()

        transport = ResponsesVoiceDirectTransport(config: .shared, telemetry: .shared, vfsMemory: vfsMemory)
        let qaConsolidator: MemoryConsolidator? = isQAMode
            ? MemoryConsolidator(store: vfsMemory, config: .shared, telemetry: .shared, enabled: false)
            : nil
        session = DesktopSession(
            state: state,
            config: .shared,
            realtime: transport,
            vfsMemory: vfsMemory,
            memoryConsolidator: qaConsolidator
        )
        composerPanel = ComposerPanelController(state: state)
        canvasPanel = DesktopCanvasPanelController(state: state)
        agentCursorPanel = AgentCursorPanelController(state: state)
        notesWindow = NotesWindowController(state: state, vfsMemory: vfsMemory)
        onboardingCoordinator = PermissionOnboardingCoordinator(state: state, config: .shared)
        permissionsWindow = PermissionsWindowController(state: state, coordinator: onboardingCoordinator)

        // Wire callbacks between UI panels, permission onboarding coordinator, and DesktopSession
        onboardingCoordinator.onPresentOnboarding = { [weak self] in
            guard let self else { return }
            if self.onboardingCoordinator.isOnboardingBlockingActive {
                self.composerPanel.hide()
            }
            self.permissionsWindow.show()
        }
        onboardingCoordinator.onBecameRunning = { [weak self] in
            guard let self else { return }
            self.permissionsWindow.close()
            self.composerPanel.show()
            self.canvasPanel.show()
            self.canvasPanel.alignToActiveScreen()
            if self.onboardingCoordinator.screenCaptureVerified || (self.onboardingCoordinator.isOnboardingBypassed && self.state.permissions.screenRecording) {
                ScreenCaptureManager.shared.warmUp()
            }
        }
        onboardingCoordinator.onAccessibilityGranted = { [weak self] in
            self?.menuBar?.refreshHotKeyTapIfNeeded()
        }
        onboardingCoordinator.onMicrophoneRevoked = { [weak self] in
            guard let self else { return }
            if self.state.isVoiceActive {
                self.session.stopVoiceSession(playCue: false)
            }
        }
        onboardingCoordinator.onRevocationStopActiveWork = { [weak self] in
            guard let self else { return }
            if self.state.isVoiceActive {
                self.session.stopVoiceSession(playCue: false)
            }
            self.session.interrupt(playCue: false)
            ScreenCaptureManager.shared.stopStream()
        }

        ScreenCaptureManager.shared.setPermissionDeniedHandler { [weak self] errorCode in
            Task { @MainActor [weak self] in
                self?.onboardingCoordinator?.handleRuntimePermissionFailure(
                    kind: .screenRecording,
                    errorCode: errorCode
                )
            }
        }

        state.onToggleVoice = { [weak self] in
            guard let self else { return }
            guard !self.onboardingCoordinator.isOnboardingBlockingActive else {
                self.permissionsWindow.show()
                return
            }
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
            guard !self.onboardingCoordinator.isOnboardingBlockingActive else {
                self.permissionsWindow.show()
                return
            }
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
            self?.onboardingCoordinator.openPermissionsManager()
        }
        state.onResetOnboarding = { [weak self] in
            self?.onboardingCoordinator.resetOnboardingOnly()
        }
        state.onResetOnboardingAndTCC = { [weak self] in
            _ = self?.onboardingCoordinator.resetOnboardingAndSystemTCC()
        }
        state.onQuit = { [weak self] in
            ScreenCaptureManager.shared.setPermissionDeniedHandler(nil)
            self?.onboardingCoordinator?.shutdown()
            self?.qaFixtureBridge?.stop()
            self?.session.shutdown()
            self?.agentCursorPanel?.forceCleanupForTermination()
            SystemCursorVisibilityGuard.shared.forceShowAll()
            NSApp.terminate(nil)
        }

        menuBar = MenuBarController(
            state: state,
            onToggleComposer: { [weak self] in
                guard let self else { return }
                if self.onboardingCoordinator.isOnboardingBlockingActive {
                    self.permissionsWindow.show()
                    return
                }
                self.composerPanel.toggleVisibility()
                if self.composerPanel.isPanelVisible {
                    self.canvasPanel.alignToActiveScreen()
                }
            },
            onFocusText: { [weak self] in
                guard let self else { return }
                if self.onboardingCoordinator.isOnboardingBlockingActive {
                    self.permissionsWindow.show()
                    return
                }
                self.composerPanel.focusTextInput()
                self.canvasPanel.alignToActiveScreen()
            }
        )

        if qaSandboxMode || (qaFixtureConfig?.sandboxMode == true) {
            QASandboxPolicy.shared.setEnabled(true)
        }

        if let qaConfig = qaFixtureConfig {
            let sessionTelemetry = self.session.telemetry
            let hooks = QAAudioFixtureHooks(
                onStartVoice: { [weak self] in
                    guard let self else { return }
                    self.composerPanel.show()
                    self.canvasPanel.alignToActiveScreen()
                    self.session.startVoiceSession()
                },
                onStopVoice: { [weak self] in
                    self?.session.stopVoiceSession()
                },
                onToggleMute: { [weak self] targetMuted in
                    guard let self else { return false }
                    if let targetMuted {
                        if self.state.isMuted != targetMuted {
                            self.session.toggleMute()
                        }
                    } else {
                        self.session.toggleMute()
                    }
                    return self.state.isMuted
                },
                onInterrupt: { [weak self] in
                    self?.session.interrupt()
                },
                onStopAll: { [weak self] in
                    self?.session.stopAll()
                },
                onResetSession: { [weak self] in
                    guard let self else { return }
                    self.session.stopAll(triggerConsolidation: false, playCue: false)
                    await self.session.resetForNextEvalCase()
                },
                onUISnapshot: { [weak self] in
                    guard let self else {
                        return QAUISnapshot(
                            ok: false,
                            phase: "idle",
                            isVoiceActive: false,
                            isMuted: false,
                            isTextComposing: false,
                            lastError: "composer_unavailable",
                            blossomStatusMode: "hidden",
                            blossomStatusLabel: "",
                            streamingAnswer: "",
                            streamingAnswerIsProse: false,
                            composerRect: nil,
                            statusPillRect: nil,
                            errorPillVisible: false,
                            desktopDrawingsCount: 0,
                            floatingLabelsCount: 0,
                            activeCanvasesCount: 0,
                            isDisplayLinkPaused: true
                        )
                    }
                    return self.composerPanel.qaUISnapshot()
                },
                sessionIDProvider: {
                    sessionTelemetry.sid
                },
                vfsIsolated: qaIsolatedVFSDirectory != nil
            )
            let bridge = QAAudioFixtureBridge(
                configuration: qaConfig,
                audioEngine: session.audio,
                hooks: hooks
            )
            do {
                try bridge.start()
                qaFixtureBridge = bridge
            } catch {
                TelemetryLogger.shared.logError("Failed to start QAAudioFixtureBridge: \(error.localizedDescription)", context: "qa_bridge")
            }
        }

        if let variant = demoVariant {
            composerPanel.show()
            canvasPanel.show()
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
            if let session = self.session, let transport = self.transport {
                Task {
                    async let authPrewarm: Void = session.prewarmAuth()
                    async let http2Prewarm: Void = transport.prewarmResponsesConnection()
                    _ = await (authPrewarm, http2Prewarm)
                }
            }
            onboardingCoordinator.start(launchContext: launchContext)
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if onboardingCoordinator?.isOnboardingBlockingActive == true {
            permissionsWindow?.show()
            return true
        }
        if let composerPanel {
            AppLifecycle.handleDockReopen(state: state, composerPanel: composerPanel)
            canvasPanel?.alignToActiveScreen()
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        ScreenCaptureManager.shared.setPermissionDeniedHandler(nil)
        onboardingCoordinator?.shutdown()
        qaFixtureBridge?.stop()
        session?.shutdown()
        agentCursorPanel?.forceCleanupForTermination()
        SystemCursorVisibilityGuard.shared.forceShowAll()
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
let qaFixtureConfig = QAAudioFixtureConfiguration.resolve(arguments: args)
let qaSandboxMode = QASandboxPolicy.parseCLIEnabled(arguments: args)
let launchContext = PermissionRelauncher.LaunchContext.parse(arguments: args)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate(
        demoVariant: demoVariant,
        qaFixtureConfig: qaFixtureConfig,
        qaSandboxMode: qaSandboxMode,
        launchContext: launchContext
    )
    app.delegate = delegate
    app.run()
}
