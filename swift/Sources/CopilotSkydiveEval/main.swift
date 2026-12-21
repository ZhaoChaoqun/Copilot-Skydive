import AppKit
import CopilotSkydive
import Foundation

@MainActor
final class EvalAppDelegate: NSObject, NSApplicationDelegate {
    private let options: EvalCLIOptions
    private let state = AppState()
    private var session: AgentSession?
    private var composerPanel: ComposerPanelController?
    private var canvasPanel: DesktopCanvasPanelController?
    private var isolatedStorage: EvalIsolatedStorage?

    init(options: EvalCLIOptions) {
        self.options = options
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ExternalAppTracker.shared.startObserving()

        do {
            let isolated = try EvalRunner.makeIsolatedStorage()
            isolatedStorage = isolated
            let session = AgentSession(
                state: state,
                config: .shared,
                taskStore: isolated.taskStore,
                vfsMemory: isolated.vfsMemory
            )
            self.session = session
            let composer = ComposerPanelController(state: state)
            let canvas = DesktopCanvasPanelController(state: state)
            self.composerPanel = composer
            self.canvasPanel = canvas
            canvas.show()

            if !options.dryRun {
                state.refreshPermissions()
                if state.permissions.screenRecording {
                    ScreenCaptureManager.shared.warmUp()
                }
            }

            Task { @MainActor [weak self] in
                guard let self else { return }
                let runner = EvalRunner(
                    state: self.state,
                    session: session,
                    composerPanel: composer,
                    options: self.options
                )
                do {
                    let report = try await runner.run()
                    session.shutdown()
                    self.isolatedStorage?.cleanup()
                    exit(report.failedCases == 0 ? 0 : 1)
                } catch {
                    let msg = "[CopilotSkydiveEval] Fatal error: \(error.localizedDescription)\n"
                    if let data = msg.data(using: .utf8) {
                        FileHandle.standardError.write(data)
                    }
                    session.shutdown()
                    self.isolatedStorage?.cleanup()
                    exit(2)
                }
            }
        } catch {
            let msg = "[CopilotSkydiveEval] Failed to initialize isolated eval storage: \(error.localizedDescription)\n"
            if let data = msg.data(using: .utf8) {
                FileHandle.standardError.write(data)
            }
            exit(2)
        }
    }
}

let evalOptions = EvalCLIOptions.parse(arguments: CommandLine.arguments)
    ?? EvalCLIOptions(suitePath: "evals/suite.json")
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = EvalAppDelegate(options: evalOptions)
    app.delegate = delegate
    app.run()
}
