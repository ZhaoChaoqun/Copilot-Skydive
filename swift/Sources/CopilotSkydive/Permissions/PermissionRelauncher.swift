import AppKit
import Darwin
import Foundation

/// Handles safe detached relaunch after Screen Recording TCC toggle, explicit user-confirmed TCC reset,
/// DMG-to-Applications handoff, launch-argument parsing, and process-level single-instance enforcement.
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
        /// Handoff from a DMG / AppTranslocation copy to an installed copy in `/Applications`
        /// (or `~/Applications`): waits for the temporary copy to exit before launching the installed copy.
        case launchInstalledApp(targetPath: String)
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
    /// Fails closed (exits non-zero) if the old PID is still alive after the ~5s timeout so `open -n` or
    /// `tccutil reset All` never runs while the previous instance is still alive.
    public static func buildCommandSpec(
        action: RelaunchAction,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        appBundlePath: String = Bundle.main.bundlePath,
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier,
        maxWaitIterations: Int = 100
    ) -> RelaunchCommandSpec {
        let iterations = max(1, maxWaitIterations)
        let waitBlock = """
        i=0
        while [ "$i" -lt \(iterations) ]; do
          if ! /bin/kill -0 "$old_pid" 2>/dev/null; then break; fi
          /bin/sleep 0.05
          i=$((i + 1))
        done
        if /bin/kill -0 "$old_pid" 2>/dev/null; then
          exit 1
        fi
        """

        switch action {
        case .screenPermission:
            let script = """
            old_pid="$1"
            app_path="$2"
            \(waitBlock)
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
            \(waitBlock)
            /usr/bin/tccutil reset All "$bundle_id" || true
            exec /usr/bin/open -g -n -a "$app_path"
            """
            return RelaunchCommandSpec(
                executablePath: "/bin/sh",
                arguments: ["-c", script, "skydive-relaunch", String(currentPID), appBundlePath, bundleIdentifier]
            )

        case .launchInstalledApp(let targetPath):
            let script = """
            old_pid="$1"
            app_path="$2"
            \(waitBlock)
            exec /usr/bin/open -a "$app_path"
            """
            return RelaunchCommandSpec(
                executablePath: "/bin/sh",
                arguments: ["-c", script, "skydive-relaunch", String(currentPID), targetPath]
            )
        }
    }

    // MARK: - Process-Level Single-Instance Guard

    private static let instanceLockMutex = NSLock()
    private static var heldLockFD: Int32 = -1

    public static func defaultInstanceLockURL(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier
    ) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("\(bundleIdentifier).instance.lock", isDirectory: false)
    }

    internal static func acquireInstanceFileLock(at lockFileURL: URL) -> Int32? {
        let dir = lockFileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(lockFileURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return nil }
        if flock(fd, LOCK_EX | LOCK_NB) != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    internal static func releaseHeldInstanceFileLock() {
        instanceLockMutex.withLock {
            if heldLockFD >= 0 {
                _ = flock(heldLockFD, LOCK_UN)
                close(heldLockFD)
                heldLockFD = -1
            }
        }
    }

    /// Checks whether another live instance of Copilot Skydive is already running and acquires a
    /// kernel-managed `flock` single-instance lock. Never exempts `--skydive-after-tcc-restart`
    /// so dual instances can never coexist.
    @MainActor
    public static func enforceSingleInstance(
        bundleIdentifier: String = Bundle.main.bundleIdentifier ?? defaultBundleIdentifier,
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier,
        lockFileURL: URL? = nil,
        runningAppsProvider: (() -> [NSRunningApplication])? = nil,
        bypassXCTestGuard: Bool = false
    ) -> Bool {
        if isRunningUnderXCTest && !bypassXCTestGuard {
            return true
        }
        let apps = runningAppsProvider?()
            ?? NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        if let existing = apps.first(where: { $0.processIdentifier != currentPID && !$0.isTerminated }) {
            existing.activate(options: [])
            return false
        }

        let targetLockURL = lockFileURL ?? defaultInstanceLockURL(bundleIdentifier: bundleIdentifier)
        let alreadyHolding = instanceLockMutex.withLock { heldLockFD >= 0 }
        if alreadyHolding {
            return true
        }
        guard let fd = acquireInstanceFileLock(at: targetLockURL) else {
            return false
        }
        instanceLockMutex.withLock {
            if heldLockFD >= 0 {
                close(fd)
            } else {
                heldLockFD = fd
            }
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
