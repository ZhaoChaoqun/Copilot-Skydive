import AppKit
import Foundation

/// Handles safe detached relaunch after Screen Recording TCC toggle, explicit user-confirmed TCC reset,
/// launch-argument parsing, and single-instance enforcement.
public enum PermissionRelauncher {
    public static let afterTCCRestartArgument = "--skydive-after-tcc-restart"
    public static let skipOnboardingEnvKey = "SKYDIVE_SKIP_ONBOARDING"
    public static let defaultBundleIdentifier = "com.copilot.skydive"

    public enum RelaunchAction: Equatable, Sendable {
        /// Relaunches cleanly after toggling Screen Recording so macOS activates the TCC grant.
        /// Never invokes `tccutil`.
        case screenPermission
        /// Explicitly requested from the MenuBar support submenu after user confirmation:
        /// waits for current process exit, resets TCC grants via `tccutil reset All`, and relaunches.
        case resetOnboardingAndTCC
    }

    public struct LaunchContext: Equatable, Sendable {
        public let isAfterTCCRestart: Bool
        public let shouldSkipOnboarding: Bool

        public init(isAfterTCCRestart: Bool = false, shouldSkipOnboarding: Bool = false) {
            self.isAfterTCCRestart = isAfterTCCRestart
            self.shouldSkipOnboarding = shouldSkipOnboarding
        }

        public static func parse(
            arguments: [String] = CommandLine.arguments,
            environment: [String: String] = ProcessInfo.processInfo.environment
        ) -> LaunchContext {
            let isAfterRestart = arguments.contains(PermissionRelauncher.afterTCCRestartArgument)

            let skipEnv = environment[PermissionRelauncher.skipOnboardingEnvKey]?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            let skipByEnv = (skipEnv == "1" || skipEnv == "true" || skipEnv == "yes")
            let skipByQA = arguments.contains(QAAudioFixtureConfiguration.socketArgName)
                || arguments.contains(QAAudioFixtureConfiguration.sandboxArgName)
            let skipByDemo = arguments.contains("--demo-ui")

            return LaunchContext(
                isAfterTCCRestart: isAfterRestart,
                shouldSkipOnboarding: skipByEnv || skipByQA || skipByDemo
            )
        }
    }

    public struct RelaunchCommandSpec: Equatable, Sendable {
        public let executablePath: String
        public let arguments: [String]

        public init(executablePath: String, arguments: [String]) {
            self.executablePath = executablePath
            self.arguments = arguments
        }
    }

    /// Builds a space-safe `/bin/sh` argument vector passing PID, app bundle path, and optional bundle ID
    /// exclusively as positional arguments (`$1`, `$2`, `$3`) — never interpolating paths into shell source.
    public static func buildCommandSpec(
        action: RelaunchAction,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        appBundlePath: String = Bundle.main.bundlePath,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier
    ) -> RelaunchCommandSpec {
        switch action {
        case .screenPermission:
            let script = """
            old_pid="$1"
            app_path="$2"
            i=0
            while [ "$i" -lt 100 ]; do
              if ! /bin/kill -0 "$old_pid" 2>/dev/null; then break; fi
              /bin/sleep 0.05
              i=$((i + 1))
            done
            exec /usr/bin/open -g -n -a "$app_path" --args \(afterTCCRestartArgument)
            """
            return RelaunchCommandSpec(
                executablePath: "/bin/sh",
                arguments: ["-c", script, "skydive-relaunch", String(currentPID), appBundlePath]
            )

        case .resetOnboardingAndTCC:
            let script = """
            old_pid="$1"
            app_path="$2"
            bundle_id="$3"
            i=0
            while [ "$i" -lt 100 ]; do
              if ! /bin/kill -0 "$old_pid" 2>/dev/null; then break; fi
              /bin/sleep 0.05
              i=$((i + 1))
            done
            /usr/bin/tccutil reset All "$bundle_id" || true
            exec /usr/bin/open -g -n -a "$app_path"
            """
            return RelaunchCommandSpec(
                executablePath: "/bin/sh",
                arguments: ["-c", script, "skydive-relaunch", String(currentPID), appBundlePath, bundleIdentifier]
            )
        }
    }

    /// Checks whether another live instance of Copilot Skydive is already running.
    /// Returns `true` if the current process should continue running, or `false` if an existing
    /// instance was activated and the current process should terminate.
    @MainActor
    public static func enforceSingleInstance(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        isAfterTCCRestart: Bool = false,
        runningAppsProvider: (() -> [NSRunningApplication])? = nil
    ) -> Bool {
        if isRunningUnderXCTest || isAfterTCCRestart {
            return true
        }
        let apps = runningAppsProvider?()
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        if let existing = apps.first(where: { $0.processIdentifier != currentPID && !$0.isTerminated }) {
            existing.activate(options: [])
            return false
        }
        return true
    }

    private static let relaunchLock = NSLock()
    private static var _isRelaunchInFlight = false

    internal static func resetRelaunchGuardForTesting() {
        relaunchLock.withLock { _isRelaunchInFlight = false }
    }

    /// Spawns the detached relauncher helper and terminates the current process cleanly.
    /// Guarded so duplicate button clicks cannot spawn multiple relaunchers.
    @discardableResult
    public static func relaunch(
        action: RelaunchAction,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        appBundlePath: String = Bundle.main.bundlePath,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier,
        processLauncher: ((RelaunchCommandSpec) throws -> Void)? = nil,
        terminateHandler: (() -> Void)? = nil
    ) -> Bool {
        let shouldProceed = relaunchLock.withLock { () -> Bool in
            if _isRelaunchInFlight { return false }
            _isRelaunchInFlight = true
            return true
        }
        guard shouldProceed else { return false }

        let spec = buildCommandSpec(
            action: action,
            currentPID: currentPID,
            appBundlePath: appBundlePath,
            bundleIdentifier: bundleIdentifier
        )

        do {
            if let processLauncher {
                try processLauncher(spec)
            } else {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: spec.executablePath)
                process.arguments = spec.arguments
                process.standardInput = FileHandle.nullDevice
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
            }
        } catch {
            relaunchLock.withLock { _isRelaunchInFlight = false }
            return false
        }

        if let terminateHandler {
            terminateHandler()
        } else {
            DispatchQueue.main.async {
                NSApp.terminate(nil)
            }
        }
        return true
    }
}
