import AppKit
import Foundation
import XCTest
@testable import CopilotSkydive

final class EnvConfigTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("skydive-envconfig-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    func testDefaultEnvPathsUsesStrictThreeTierModelWithoutCwdOrProjectDir() {
        let defaultPaths = EnvConfig.defaultEnvPaths(environment: [:])
        let cwdEnv = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent(".env")
            .standardizedFileURL.path
        let parentCwdEnv = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .deletingLastPathComponent()
            .appendingPathComponent(".env")
            .standardizedFileURL.path

        XCTAssertFalse(defaultPaths.isEmpty, "defaultEnvPaths must include Application Support/.env")
        XCTAssertTrue(
            defaultPaths[0].standardizedFileURL.path.hasSuffix("/Application Support/CopilotSkydive/.env"),
            "Highest-priority .env path must be Application Support/CopilotSkydive/.env, got \(defaultPaths[0].path)"
        )
        for path in defaultPaths {
            let std = path.standardizedFileURL.path
            XCTAssertNotEqual(std, cwdEnv, "defaultEnvPaths must never read cwd/.env")
            XCTAssertNotEqual(std, parentCwdEnv, "defaultEnvPaths must never read ../.env")
        }
        if defaultPaths.count > 1, let bundleRes = Bundle.main.resourceURL?.appendingPathComponent(".env").standardizedFileURL.path {
            XCTAssertEqual(
                defaultPaths[1].standardizedFileURL.path,
                bundleRes,
                "Bundle Resources/.env must be strictly below Application Support/.env as lowest-priority fallback"
            )
        }

        // Explicit SKYDIVE_ENV_FILE replaces Application Support/.env while keeping Bundle Resources/.env strictly below it.
        let explicitPath = "/tmp/skydive-explicit-test-\(UUID().uuidString).env"
        let explicitPaths = EnvConfig.defaultEnvPaths(environment: ["SKYDIVE_ENV_FILE": explicitPath])
        XCTAssertEqual(
            explicitPaths.first?.standardizedFileURL.path,
            URL(fileURLWithPath: explicitPath).standardizedFileURL.path
        )
        XCTAssertFalse(
            explicitPaths.contains { $0.standardizedFileURL.path.hasSuffix("/Application Support/CopilotSkydive/.env") },
            "When SKYDIVE_ENV_FILE is set, Application Support/.env must not also be loaded"
        )
    }

    func testPrecedenceProcessEnvBeatsUserDotEnvBeatsBundleFallback() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let userEnv = dir.appendingPathComponent("user.env")
        let bundleEnv = dir.appendingPathComponent("bundle.env")
        try """
        AZURE_OPENAI_ENDPOINT=https://chaoqun-skydive-jpe.cognitiveservices.azure.com
        SKYDIVE_RESPONSES_MODEL=gpt-4.1-user
        """.write(to: userEnv, atomically: true, encoding: .utf8)
        try """
        AZURE_OPENAI_ENDPOINT=https://voice-live-tip-resource.openai.azure.com
        SKYDIVE_RESPONSES_MODEL=gpt-4.1-bundle
        SKYDIVE_BUNDLE_ONLY=bundle_default
        """.write(to: bundleEnv, atomically: true, encoding: .utf8)

        let cfg = EnvConfig.load(
            searchPaths: [userEnv, bundleEnv],
            environment: ["SKYDIVE_RESPONSES_MODEL": "gpt-4.1-cli"]
        )

        XCTAssertEqual(cfg.azureEndpoint, "https://chaoqun-skydive-jpe.cognitiveservices.azure.com")
        XCTAssertEqual(cfg.responsesModel, "gpt-4.1-cli")
        XCTAssertEqual(cfg["SKYDIVE_BUNDLE_ONLY"], "bundle_default")
        XCTAssertEqual(cfg.resolvedEndpointHost, "chaoqun-skydive-jpe.openai.azure.com")
        XCTAssertEqual(cfg.source(forKey: "SKYDIVE_RESPONSES_MODEL"), "process_env")
        XCTAssertEqual(cfg.source(forKey: "AZURE_OPENAI_ENDPOINT"), "custom_dotenv_0")
        XCTAssertEqual(cfg.source(forKey: "SKYDIVE_BUNDLE_ONLY"), "custom_dotenv_1")
        XCTAssertEqual(cfg.resolvedEndpointSource, "custom_dotenv_0")

        // Verify explicit SKYDIVE_ENV_FILE gets redacted "explicit_env_file" label without leaking path.
        let cfgExplicit = EnvConfig.load(
            searchPaths: [userEnv, bundleEnv],
            environment: ["SKYDIVE_ENV_FILE": userEnv.path]
        )
        XCTAssertEqual(cfgExplicit.source(forKey: "AZURE_OPENAI_ENDPOINT"), "explicit_env_file")
        XCTAssertEqual(cfgExplicit.resolvedEndpointSource, "explicit_env_file")
    }

    func testPairedCredentialGuardClearsInheritedLowerPriorityApiKeyOnEndpointOverride() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let highEnv = dir.appendingPathComponent("high.env")
        let lowEnv = dir.appendingPathComponent("low.env")
        let oldSecret = "super-secret-old-azure-key-999"
        let oldDecisionSecret = "super-secret-old-decision-key-888"

        try """
        AZURE_OPENAI_ENDPOINT=https://voice-live-tip-resource.openai.azure.com
        AZURE_OPENAI_API_KEY=\(oldSecret)
        SKYDIVE_DECISION_ENDPOINT=https://old-decision.services.ai.azure.com
        SKYDIVE_DECISION_API_KEY=\(oldDecisionSecret)
        """.write(to: lowEnv, atomically: true, encoding: .utf8)

        // High-priority .env switches endpoints (e.g. Entra ID auth, no API key).
        try """
        AZURE_OPENAI_ENDPOINT=https://chaoqun-skydive-jpe.cognitiveservices.azure.com
        SKYDIVE_DECISION_ENDPOINT=https://chaoqun-skydive-jpe.services.ai.azure.com
        """.write(to: highEnv, atomically: true, encoding: .utf8)

        let cfg = EnvConfig.load(searchPaths: [highEnv, lowEnv], environment: [:])
        XCTAssertEqual(cfg.azureEndpoint, "https://chaoqun-skydive-jpe.cognitiveservices.azure.com")
        XCTAssertNil(cfg.azureApiKey, "Overriding AZURE_OPENAI_ENDPOINT without a key MUST clear inherited lower-priority AZURE_OPENAI_API_KEY")
        XCTAssertEqual(cfg.decisionEndpoint, "https://chaoqun-skydive-jpe.services.ai.azure.com")
        XCTAssertNil(cfg.decisionApiKey, "Overriding SKYDIVE_DECISION_ENDPOINT without a key MUST clear inherited lower-priority SKYDIVE_DECISION_API_KEY")
        XCTAssertEqual(cfg.clearedInheritedKeys, ["AZURE_OPENAI_API_KEY", "SKYDIVE_DECISION_API_KEY"])
        XCTAssertNil(cfg.source(forKey: "AZURE_OPENAI_API_KEY"))

        // Process environment overriding AZURE_OPENAI_ENDPOINT without AZURE_OPENAI_API_KEY also clears .env key.
        let cfgProcessOverride = EnvConfig.load(
            searchPaths: [lowEnv],
            environment: ["AZURE_OPENAI_ENDPOINT": "https://override-from-env.openai.azure.com"]
        )
        XCTAssertEqual(cfgProcessOverride.azureEndpoint, "https://override-from-env.openai.azure.com")
        XCTAssertNil(cfgProcessOverride.azureApiKey)
        XCTAssertEqual(cfgProcessOverride.clearedInheritedKeys, ["AZURE_OPENAI_API_KEY"])
        XCTAssertEqual(cfgProcessOverride.source(forKey: "AZURE_OPENAI_ENDPOINT"), "process_env")

        // Negative control 1: higher-priority source supplies BOTH endpoint and matching key -> preserved!
        let cfgBoth = EnvConfig.load(
            searchPaths: [lowEnv],
            environment: [
                "AZURE_OPENAI_ENDPOINT": "https://new-with-key.openai.azure.com",
                "AZURE_OPENAI_API_KEY": "new-key-123"
            ]
        )
        XCTAssertEqual(cfgBoth.azureEndpoint, "https://new-with-key.openai.azure.com")
        XCTAssertEqual(cfgBoth.azureApiKey, "new-key-123")
        XCTAssertTrue(cfgBoth.clearedInheritedKeys.isEmpty)

        // Negative control 2: higher-priority source supplies ONLY API key -> keeps lower endpoint + uses higher key!
        let cfgKeyOnly = EnvConfig.load(
            searchPaths: [lowEnv],
            environment: ["AZURE_OPENAI_API_KEY": "rotated-key-456"]
        )
        XCTAssertEqual(cfgKeyOnly.azureEndpoint, "https://voice-live-tip-resource.openai.azure.com")
        XCTAssertEqual(cfgKeyOnly.azureApiKey, "rotated-key-456")
        XCTAssertTrue(cfgKeyOnly.clearedInheritedKeys.isEmpty)

        // Negative control 3 (Round-1 P1): higher-priority layer exports the EXACT SAME normalized endpoint
        // (including trailing slash, case, or .cognitiveservices vs .openai on the same Azure resource) ->
        // MUST preserve inherited lower-priority AZURE_OPENAI_API_KEY!
        let cfgSameEndpointSlash = EnvConfig.load(
            searchPaths: [lowEnv],
            environment: ["AZURE_OPENAI_ENDPOINT": "https://VOICE-LIVE-TIP-RESOURCE.cognitiveservices.azure.com/"]
        )
        XCTAssertEqual(
            cfgSameEndpointSlash.azureApiKey,
            oldSecret,
            "Exporting the same normalized Azure resource endpoint MUST NOT wipe inherited AZURE_OPENAI_API_KEY"
        )
        XCTAssertTrue(cfgSameEndpointSlash.clearedInheritedKeys.isEmpty)

        // Round-1 P1: Changing AZURE_OPENAI_ENDPOINT when SKYDIVE_DECISION_ENDPOINT is NOT explicitly pinned
        // ALSO moves the derived decision endpoint -> MUST clear inherited SKYDIVE_DECISION_API_KEY!
        let derivedLowEnv = dir.appendingPathComponent("derived-low.env")
        try """
        AZURE_OPENAI_ENDPOINT=https://old-main.openai.azure.com
        AZURE_OPENAI_API_KEY=old-main-key
        SKYDIVE_DECISION_API_KEY=old-derived-decision-key
        """.write(to: derivedLowEnv, atomically: true, encoding: .utf8)
        let cfgDerivedCleared = EnvConfig.load(
            searchPaths: [derivedLowEnv],
            environment: ["AZURE_OPENAI_ENDPOINT": "https://new-main.cognitiveservices.azure.com"]
        )
        XCTAssertNil(cfgDerivedCleared.azureApiKey)
        XCTAssertNil(
            cfgDerivedCleared.decisionApiKey,
            "Changing AZURE_OPENAI_ENDPOINT without explicit SKYDIVE_DECISION_ENDPOINT must clear inherited SKYDIVE_DECISION_API_KEY"
        )
        XCTAssertEqual(cfgDerivedCleared.clearedInheritedKeys, ["AZURE_OPENAI_API_KEY", "SKYDIVE_DECISION_API_KEY"])

        // Negative control 4: When SKYDIVE_DECISION_ENDPOINT IS explicitly pinned in lower layer, changing
        // AZURE_OPENAI_ENDPOINT only clears AZURE_OPENAI_API_KEY and preserves pinned SKYDIVE_DECISION_API_KEY.
        let cfgPinnedDecision = EnvConfig.load(
            searchPaths: [lowEnv],
            environment: ["AZURE_OPENAI_ENDPOINT": "https://brand-new-main.openai.azure.com"]
        )
        XCTAssertNil(cfgPinnedDecision.azureApiKey)
        XCTAssertEqual(cfgPinnedDecision.decisionApiKey, oldDecisionSecret)
        XCTAssertEqual(cfgPinnedDecision.clearedInheritedKeys, ["AZURE_OPENAI_API_KEY"])

        // Round-2 P1: Derived -> explicit SKYDIVE_DECISION_ENDPOINT switch to a different resource MUST clear
        // inherited SKYDIVE_DECISION_API_KEY (previously skipped because lower layer had no explicit SKYDIVE_DECISION_ENDPOINT).
        let cfgDerivedToExplicitDiff = EnvConfig.load(
            searchPaths: [derivedLowEnv],
            environment: ["SKYDIVE_DECISION_ENDPOINT": "https://other-decision.services.ai.azure.com"]
        )
        XCTAssertEqual(cfgDerivedToExplicitDiff.azureApiKey, "old-main-key", "Main resource endpoint did not change")
        XCTAssertNil(
            cfgDerivedToExplicitDiff.decisionApiKey,
            "Switching Decision from derived Resource A to explicit Resource B MUST clear inherited SKYDIVE_DECISION_API_KEY"
        )
        XCTAssertEqual(cfgDerivedToExplicitDiff.clearedInheritedKeys, ["SKYDIVE_DECISION_API_KEY"])

        // Negative control 5: Derived -> explicit SKYDIVE_DECISION_ENDPOINT on the SAME normalized Azure resource preserves key!
        let cfgDerivedToExplicitSame = EnvConfig.load(
            searchPaths: [derivedLowEnv],
            environment: ["SKYDIVE_DECISION_ENDPOINT": "https://old-main.services.ai.azure.com/"]
        )
        XCTAssertEqual(cfgDerivedToExplicitSame.decisionApiKey, "old-derived-decision-key")
        XCTAssertTrue(cfgDerivedToExplicitSame.clearedInheritedKeys.isEmpty)

        // Zero secret leakage across provenance & conflict structures.
        let serializedProvenance = "\(cfg.sources) \(cfg.overrideConflicts) \(cfg.clearedInheritedKeys)"
        XCTAssertFalse(serializedProvenance.contains(oldSecret))
        XCTAssertFalse(serializedProvenance.contains(oldDecisionSecret))
        XCTAssertFalse(serializedProvenance.contains(dir.path), "Provenance labels must never expose raw filesystem paths")
    }

    func testCloudDecisionSidecarNeverSplicesMainAzureApiKeyOntoDifferentExplicitDecisionEndpoint() {
        // Explicit SKYDIVE_DECISION_ENDPOINT on a DIFFERENT resource without SKYDIVE_DECISION_API_KEY
        // must NEVER fall back to main AZURE_OPENAI_API_KEY!
        let crossResourceCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://main-resource.openai.azure.com",
            "AZURE_OPENAI_API_KEY": "main-resource-secret",
            "SKYDIVE_DECISION_ENDPOINT": "https://other-decision-resource.services.ai.azure.com",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
        ])
        XCTAssertFalse(CloudDecisionSidecarClient.decisionEndpointMatchesMainAzureResource(config: crossResourceCfg))
        let crossClient = CloudDecisionSidecarClient(config: crossResourceCfg, auth: AuthProvider(config: crossResourceCfg))
        XCTAssertFalse(
            crossClient.usesMainAzureApiKeyFallbackForTesting,
            "Different explicit SKYDIVE_DECISION_ENDPOINT must use Entra ID or its own key, never main AZURE_OPENAI_API_KEY"
        )

        // Same Azure resource (.openai.azure.com <-> .services.ai.azure.com) MAY share main AZURE_OPENAI_API_KEY.
        let sameResourceCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "same-resource-secret",
            "SKYDIVE_DECISION_ENDPOINT": "https://chaoqun-skydive-jpe.services.ai.azure.com",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
        ])
        XCTAssertTrue(CloudDecisionSidecarClient.decisionEndpointMatchesMainAzureResource(config: sameResourceCfg))
        let sameClient = CloudDecisionSidecarClient(config: sameResourceCfg, auth: AuthProvider(config: sameResourceCfg))
        XCTAssertTrue(sameClient.usesMainAzureApiKeyFallbackForTesting)

        // Derived decision endpoint (no explicit SKYDIVE_DECISION_ENDPOINT) shares the main resource.
        let derivedCfg = EnvConfig(values: [
            "AZURE_OPENAI_ENDPOINT": "https://chaoqun-skydive-jpe.cognitiveservices.azure.com",
            "AZURE_OPENAI_API_KEY": "derived-resource-secret",
            "SKYDIVE_DECISION_DEPLOYMENT": "ms-decision-1-1",
            "SKYDIVE_CLOUD_DECISION_MODE": "active",
        ])
        XCTAssertTrue(CloudDecisionSidecarClient.decisionEndpointMatchesMainAzureResource(config: derivedCfg))
    }

    func testBuildScriptGatesProjectDirInjectionBehindExplicitOptIn() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let buildScript = try String(
            contentsOf: repoRoot.appendingPathComponent("scripts/build_swift_app.sh"),
            encoding: .utf8
        )
        XCTAssertTrue(buildScript.contains("SKYDIVE_INJECT_PROJECT_DIR"))
        XCTAssertTrue(buildScript.contains(#"if [[ "$DISTRIBUTION_BUILD" != "1" && "$INJECT_PROJECT_DIR" == "1" ]]; then"#))
    }

    @MainActor
    func testStartupObservabilityLogsEndpointHostSourceConflictsAndMenuBarDiagnostics() throws {
        _ = NSApplication.shared
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let highEnv = dir.appendingPathComponent("high.env")
        let lowEnv = dir.appendingPathComponent("low.env")
        let secretValue = "sk-never-log-this-secret-value-777"
        try """
        AZURE_OPENAI_ENDPOINT=https://voice-live-tip-resource.openai.azure.com/openai/v1?api-key=\(secretValue)
        AZURE_OPENAI_API_KEY=\(secretValue)
        """.write(to: lowEnv, atomically: true, encoding: .utf8)
        try """
        AZURE_OPENAI_ENDPOINT=https://chaoqun-skydive-jpe.cognitiveservices.azure.com/openai/v1?foo=bar
        """.write(to: highEnv, atomically: true, encoding: .utf8)

        let cfg = EnvConfig.load(
            searchPaths: [highEnv, lowEnv],
            environment: ["SKYDIVE_ENV_FILE": highEnv.path]
        )

        let suite = "skydive.envconfig.obs.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(userDefaults: defaults)

        // Menu bar support submenu displays redacted resolved host only.
        let menuBar = MenuBarController(state: state, config: cfg, onToggleComposer: {}, onFocusText: {})
        defer { menuBar.stop() }
        XCTAssertEqual(menuBar.endpointDiagnosticMenuTitleForTesting, "服务端点：chaoqun-skydive-jpe.openai.azure.com")

        // Telemetry emits redacted session.start + one-time config.override_applied with zero secret leakage.
        let telemetryURL = dir.appendingPathComponent("events.jsonl")
        let telemetry = TelemetryLogger(config: cfg, enabledOverride: true, eventsFileURL: telemetryURL, asyncIOOverride: false)
        let session = DesktopSession(
            state: state,
            config: cfg,
            telemetry: telemetry,
            captureFrameHook: { _ in nil }
        )

        session.dispatchEventForTesting(.connected(backend: "Responses Direct (gpt-4.1)"))
        session.dispatchEventForTesting(.connected(backend: "Responses Direct (gpt-4.1)"))
        telemetry.flush()

        let raw = try String(contentsOf: telemetryURL, encoding: .utf8)
        XCTAssertFalse(raw.contains(secretValue), "Telemetry must NEVER leak API keys or query secrets")
        XCTAssertFalse(raw.contains("foo=bar"), "endpoint_host must strip query/path")
        XCTAssertFalse(raw.contains(dir.path), "Telemetry must NEVER leak raw filesystem paths")

        let records: [[String: Any]] = raw.split(separator: "\n").compactMap { line in
            guard let data = line.data(using: .utf8) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
        let sessionStartEvents = records.filter { ($0["name"] as? String) == "session.start" }
        XCTAssertEqual(sessionStartEvents.count, 1)
        let sessionStart = try XCTUnwrap(sessionStartEvents.first)
        XCTAssertEqual(sessionStart["endpoint_host"] as? String, "chaoqun-skydive-jpe.openai.azure.com")
        XCTAssertEqual(sessionStart["endpoint_source"] as? String, "explicit_env_file")

        let overrideEvents = records.filter { ($0["name"] as? String) == "config.override_applied" }
        XCTAssertEqual(overrideEvents.count, 1, "config.override_applied must be emitted exactly once on startup")
        let overrideEvent = try XCTUnwrap(overrideEvents.first)
        XCTAssertEqual(overrideEvent["conflict_count"] as? Int, 1)
        let cleared = try XCTUnwrap(overrideEvent["cleared_inherited_keys"] as? [String])
        XCTAssertEqual(cleared, ["AZURE_OPENAI_API_KEY"])
        let conflicts = try XCTUnwrap(overrideEvent["conflicts"] as? [[String: Any]])
        XCTAssertEqual(conflicts.first?["key"] as? String, "AZURE_OPENAI_ENDPOINT")
        XCTAssertEqual(conflicts.first?["winning_source"] as? String, "explicit_env_file")
        XCTAssertEqual(conflicts.first?["overridden_sources"] as? [String], ["custom_dotenv_0"])
    }

    func testTranscriptionIdleDormancySecondsDefaultsTo300AndHonorsOverridesAndDisable() {
        let defaultCfg = EnvConfig(values: [:])
        XCTAssertEqual(defaultCfg.transcriptionIdleDormancySeconds, 300.0)

        let txDefault = ResponsesVoiceDirectTransport.makeTranscriptionConfiguration(config: defaultCfg)
        XCTAssertEqual(txDefault.idleDormancySeconds, 300.0)
        XCTAssertEqual(txDefault.keepalivePingIntervalSeconds, 25.0)

        let overrideCfg = EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "180"])
        XCTAssertEqual(overrideCfg.transcriptionIdleDormancySeconds, 180.0)

        let disabledZeroCfg = EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "0"])
        XCTAssertEqual(disabledZeroCfg.transcriptionIdleDormancySeconds, 0.0)

        let disabledNegCfg = EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "-15"])
        XCTAssertEqual(disabledNegCfg.transcriptionIdleDormancySeconds, 0.0)

        let invalidCfg = EnvConfig(values: ["SKYDIVE_TRANSCRIPTION_IDLE_DORMANCY_SECONDS": "not_a_number"])
        XCTAssertEqual(invalidCfg.transcriptionIdleDormancySeconds, 300.0)
    }
}
