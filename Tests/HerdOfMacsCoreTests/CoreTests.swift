import XCTest
import Yams
@testable import HerdOfMacsCore

final class RecordingRunner: Running {
    var calls: [Invocation] = []
    var respond: (Invocation) throws -> ProcessResult = { _ in ProcessResult(status: 0, output: "") }
    /// `RemoteSessions.listAll` asks several machines at once.
    private let lock = NSLock()
    func run(_ invocation: Invocation) throws -> ProcessResult {
        lock.withLock { calls.append(invocation) }
        return try respond(invocation)
    }
}
final class RecordingMessenger: Messaging {
    var messages: [String] = []
    var documents: [URL] = []
    var fail = false
    func send(_ text: String) async throws {
        if fail { throw VitalsError("simulated network failure") }
        messages.append(text)
    }
    func document(_ file: URL, caption: String) async throws { documents.append(file) }
}
/// CI sets a variable that stops every prompt, also those that a test answers.
func allowPrompts() { for name in ["CI", "NONINTERACTIVE", "DEBIAN_FRONTEND"] { unsetenv(name) } }

class TemporaryTest: XCTestCase {
    override class func setUp() { super.setUp(); allowPrompts() }
    var directory: URL!
    var paths: Paths!
    var repository: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent() }
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("herd-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        paths = try Paths(environment: ["HOME": directory.path], repository: repository)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }
}

final class ConfigurationTests: TemporaryTest {
    func testDefaultsAndFalseZeroArePreserved() throws {
        let settings = try Settings.parse("features: {prevent_sleep: false}\ntempwatch: {realert_seconds: 0}\nupdate: {schedule: {weekday: 0}, tools: []}")
        XCTAssertEqual(settings.features?.prevent_sleep, false)
        XCTAssertNil(settings.features?.restart_after_power_loss)
        XCTAssertEqual(Installer.pmsetCommands(settings.features), [])
        let both = try Settings.parse("features: {prevent_sleep: true, restart_after_power_loss: true}")
        XCTAssertEqual(Installer.pmsetCommands(both.features), [["-a", "sleep", "0"], ["-a", "autorestart", "1"]])
        let listing = "User admin may run the following commands on mac:\n    (ALL) ALL\n    (root) NOPASSWD: /usr/bin/powermetrics, /usr/bin/pmset -a sleep 0\n"
        XCTAssertEqual(Installer.passwordless(listing), ["/usr/bin/powermetrics", "/usr/bin/pmset -a sleep 0"])
        // sudo wraps at 80 columns when stdout is a file, as in ProcessRunner.
        let wrapped = "    (root) NOPASSWD: /usr/bin/powermetrics, /usr/bin/pmset -a sleep 0,\n        /usr/bin/pmset -a autorestart 1\n"
        XCTAssertEqual(Installer.passwordless(wrapped), ["/usr/bin/powermetrics", "/usr/bin/pmset -a sleep 0", "/usr/bin/pmset -a autorestart 1"])
        XCTAssertEqual(settings.realert, 0)
        XCTAssertEqual(settings.schedule["Weekday"], 0)
        XCTAssertEqual(settings.update?.tools, [])
        XCTAssertEqual(settings.warnAverage, 85)
    }
    func testInvalidConfigFailsInsteadOfSilentlyDefaulting() throws {
        XCTAssertThrowsError(try Settings.parse("remote_control: {enabled: maybe}"))
        let defaults = try Settings.parse("{}")
        XCTAssertEqual([defaults.swapDegraded, defaults.swapCritical, defaults.energyPrice], [16, 32, 0.3623])
        XCTAssertEqual(defaults.currency, "€")
        XCTAssertEqual(try Settings.parse("energy: {price_per_kwh: 0.18, currency: $}").currency, "$")
        for config in ["swap: {degraded_gib: 0}", "swap: {degraded_gib: 40, critical_gib: 32}", "swap: {critical_gib: .inf}",
                       "energy: {price_per_kwh: -1}", "energy: {price_per_kwh: .nan}", "energy: {currency: ''}"] {
            XCTAssertThrowsError(try Settings.parse(config), config)
        }
        for config in ["tempwatch: {consecutive: 0}", "update: {schedule: {hour: 24}}", "remote_control: {worktree: maybe}", "tempwatch: {warn_avg: hot}"] {
            XCTAssertThrowsError(try Settings.parse(config))
        }
    }
    func testNtfyTopicIsOptionalValidatedAndNeverEchoed() throws {
        XCTAssertNil(try Settings.parse("{}").ntfy)
        for topic in ["a", "Mac_1-x", String(repeating: "a", count: 64)] {
            XCTAssertEqual(try Settings.parse("ntfy: {topic: \(topic)}").ntfy?.topic, topic)
        }
        for topic in ["", "secret/x", "secret x", "secret.x", "sécret", "secret\\n", String(repeating: "a", count: 65)] {
            XCTAssertThrowsError(try Settings.parse("ntfy: {topic: \"\(topic)\"}"), topic) {
                XCTAssertEqual(String(describing: $0), "ntfy.topic in config.yaml must be 1 to 64 characters from A-Z a-z 0-9 _ -")
            }
        }
        XCTAssertThrowsError(try Settings.parse("ntfy: {}"))
        for broken in ["ntfy:\n  topic: \"secret", "ntfy:\n  topic: secret: x", "ntfy: secret", "ntfy: {topic: [secret]}"] {
            XCTAssertThrowsError(try Settings.parse(broken), broken) { XCTAssertFalse(String(describing: $0).contains("secret"), "\($0)") }
        }
        XCTAssertThrowsError(try Settings.parse("ntfy:\n  topic: secret: x")) {
            XCTAssertEqual(String(describing: $0), "config.yaml is not valid YAML (line:column 2:16)")
        }
    }
    func testRepositoryExampleParses() throws {
        let settings = try Settings.parse(String(contentsOf: repository.appendingPathComponent("config.example.yaml")))
        XCTAssertEqual(settings.update?.tools?.count, 8)
        XCTAssertNil(settings.marketplaceWarning)
    }
    func testMarketplaceCheckAcceptsUnrestrictedToolsAndReportsExcludedSteps() throws {
        for text in ["{}", "update: {}", "update: {tools: []}", "update: {tools: [claude_code_plugins, custom_commands]}"] {
            XCTAssertNil(try Settings.parse(text).marketplaceWarning)
        }
        let settings = try Settings.parse("update: {tools: [brew_formula, claude_code_plugins]}")
        XCTAssertEqual(settings.missingMarketplaceSteps, ["custom_commands"])
        XCTAssertTrue(settings.marketplaceWarning?.contains("herd check config --repair") == true)
    }
    func testRepairBacksUpSettingsAndPreservesValuesPermissionsAndSymlink() throws {
        let file = paths.config.appendingPathComponent("config.yaml")
        let target = directory.appendingPathComponent("settings.yaml")
        let original = """
        # Keep this comment in the backup.
        machine_name: Custom Mac
        authrestart: {dotsecenv_vault: ~/private-vault}
        features: {prevent_sleep: false}
        update:
          tools: [brew_formula, claude_code_plugins]
          schedule: {hour: 9}
          restart: [{command: 'echo custom'}]
        custom: {text: 'true', number: 42, nested: [a, b]}
        """
        try atomicWrite(original, to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
        try FileManager.default.createDirectory(at: paths.config, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
        let message = try Installer.repairConfiguration(paths)
        let result = try Settings.load(paths)
        XCTAssertEqual(result.update?.tools, ["brew_formula", "claude_code_plugins", "custom_commands"])
        XCTAssertEqual(result.machine_name, "Custom Mac")
        XCTAssertEqual(result.features?.prevent_sleep, false)
        XCTAssertEqual(result.update?.schedule?.hour, 9)
        XCTAssertEqual(result.update?.restart?.first?.command, "echo custom")
        XCTAssertEqual(result.authrestart?.dotsecenv_vault, "~/private-vault")
        XCTAssertEqual(try Yams.compose(yaml: readText(target))?["custom"], try Yams.compose(yaml: original)?["custom"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: file.path), target.path)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? Int, 0o600)
        let backups = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix("settings.yaml.bak-") }
        XCTAssertEqual(backups.count, 1)
        XCTAssertEqual(readText(try XCTUnwrap(backups.first)), original)
        XCTAssertTrue(message.contains("Backup:"))
        let repaired = readText(file)
        _ = try Installer.repairConfiguration(paths)
        XCTAssertEqual(readText(file), repaired)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasPrefix("settings.yaml.bak-") }.count, 1)
    }
    func testRepairLeavesUnrestrictedAndInvalidSettingsUntouched() throws {
        let file = paths.config.appendingPathComponent("config.yaml")
        for text in ["# custom\nmachine_name: Custom\n", "update: {tools: []}\n"] {
            try atomicWrite(text, to: file)
            _ = try Installer.repairConfiguration(paths)
            XCTAssertEqual(readText(file), text)
        }
        for text in ["update: [", "update: {tools: 42}", "update: {tools: [brew_formula], schedule: {hour: 24}}"] {
            try atomicWrite(text, to: file)
            XCTAssertThrowsError(try Installer.repairConfiguration(paths))
            XCTAssertEqual(readText(file), text)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: paths.config.path).contains { $0.contains(".bak-") })
    }
    func testRepairCreatesMissingConfigurationFromExample() throws {
        _ = try Installer.repairConfiguration(paths)
        XCTAssertEqual(readText(paths.config.appendingPathComponent("config.yaml")), readText(repository.appendingPathComponent("config.example.yaml")))
        XCTAssertNil(try Settings.load(paths).marketplaceWarning)
    }
    func testConfigCLICheckAndRepairNeedNoCredentialsOrSystemInstallation() throws {
        let runner = ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path])
        let executable = repository.appendingPathComponent(".build/debug/herd").path
        for arguments in [["check", "config"], ["config"], ["check", "config", "repair"]] {
            let result = try runner.run(Invocation(executable: executable, arguments: arguments))
            XCTAssertNotEqual(result.status, 0)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        let file = paths.config.appendingPathComponent("config.yaml")
        let original = "update: {tools: [brew_formula]}\n"
        try atomicWrite(original, to: file)
        let missing = try runner.run(Invocation(executable: executable, arguments: ["check", "config"]))
        XCTAssertNotEqual(missing.status, 0)
        XCTAssertTrue(missing.output.contains("claude_code_plugins"), missing.output)
        XCTAssertTrue(missing.output.contains("custom_commands"), missing.output)
        XCTAssertEqual(readText(file), original)
        let repair = try runner.run(Invocation(executable: executable, arguments: ["check", "config", "--repair"]))
        XCTAssertEqual(repair.status, 0, repair.output)
        let checked = try runner.run(Invocation(executable: executable, arguments: ["check", "config"]))
        XCTAssertEqual(checked.status, 0, checked.output)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.data.path))
    }
}

final class DatabaseTests: TemporaryTest {
    func testParametersAndReadOnlyAccess() throws {
        let database = try Database(paths.database)
        let name = "O'Brien'); DROP TABLE health_checks; --"
        try database.insertHealth(["timestamp": .text("2026-01-01"), "thermal_pressure": .text(name), "cpu_die_temp_avg": .number(42.12), "swap_used_mb": .null])
        let read = try Database(paths.database, readOnly: true)
        let row = try XCTUnwrap(read.query("SELECT * FROM health_checks").first)
        XCTAssertEqual(row["thermal_pressure"], .text(name))
        XCTAssertEqual(row["cpu_die_temp_avg"], .number(42.12))
        XCTAssertEqual(row["swap_used_mb"], .null)
        XCTAssertThrowsError(try read.query("DELETE FROM health_checks"))
    }
    func testLegacyTemperatureColumnMigrationIsIdempotent() throws {
        let database = try Database(paths.database)
        try database.query("DROP TABLE health_checks")
        try database.query("CREATE TABLE health_checks(id INTEGER PRIMARY KEY,timestamp TEXT)")
        try database.query("INSERT INTO health_checks(timestamp) VALUES ('existing')")
        for _ in 0..<2 {
            let migrated = try Database(paths.database)
            let row = try XCTUnwrap(migrated.query("SELECT * FROM health_checks").first)
            XCTAssertEqual(row["timestamp"], .text("existing"))
            XCTAssertEqual(row["cpu_die_temp_avg"], .null)
            XCTAssertEqual(row["cpu_die_temp_max"], .null)
        }
    }
    func testJobLockExcludesAnotherWriterAndReleases() throws {
        let file = directory.appendingPathComponent("job.lock")
        var lock: JobLock? = try JobLock(file)
        XCTAssertTrue(JobLock.isHeld(file))
        XCTAssertThrowsError(try JobLock(file))
        withExtendedLifetime(lock) {}
        lock = nil
        XCTAssertFalse(JobLock.isHeld(file))
    }
}

final class TemperatureTests: TemporaryTest {
    func testNoSensorDataIsAnErrorAndJSONEscapesSensorNames() throws {
        XCTAssertThrowsError(try TemperatureSample(sensors: [:]))
        XCTAssertThrowsError(try TemperatureSample(sensors: ["tdie": .nan, "battery": 20]))
        let sample = try TemperatureSample(sensors: ["tdie\"one": 40.12, "tdie2": 50.12, "invalid": 200])
        XCTAssertEqual(sample.cpu_die_avg, 45.12)
        let full = try TemperatureSample(sensors: ["tdie": 40], smc: ["Ta0p": 33.3, "TW0P": 29, "Tbad": 0])
        XCTAssertEqual(full.smc, ["Ta0p": 33.3, "TW0P": 29])
        XCTAssertEqual(try JSONDecoder().decode(TemperatureSample.self, from: JSONEncoder().encode(sample)), sample)
    }
    func testSustainedSpikeRealertAndRecovery() throws {
        let settings = try Settings.parse("{}")
        var state = TemperatureState()
        XCTAssertNil(state.advance(average: 85, settings: settings, now: 100))
        XCTAssertEqual(state.advance(average: 85, settings: settings, now: 160), .spike)
        XCTAssertNil(state.advance(average: 90, settings: settings, now: 220))
        XCTAssertEqual(state.advance(average: 90, settings: settings, now: 1960), .spike)
        XCTAssertEqual(state.advance(average: 70, settings: settings, now: 2020), .recovery)
        XCTAssertEqual(state.streak, 0)
        XCTAssertFalse(state.alerted)
        XCTAssertEqual(try TemperatureState(text: state.text), state)
    }
    func testWatcherPersistsOnlySpikeSamplesAndRetriesFailedAlerts() async throws {
        let messenger = RecordingMessenger()
        let watcher = TemperatureWatcher(paths: paths, settings: try Settings.parse("{}"), messenger: messenger)
        let hot = try TemperatureSample(sensors: ["tdie": 90])
        _ = try await watcher.run(sample: hot)
        messenger.fail = true
        do { _ = try await watcher.run(sample: hot); XCTFail("Expected failed notification") } catch {}
        XCTAssertFalse(try TemperatureState(text: readText(paths.data.appendingPathComponent("tempwatch_state"))).alerted)
        messenger.fail = false
        _ = try await watcher.run(sample: hot)
        _ = try await watcher.run(sample: TemperatureSample(sensors: ["tdie": 60]))
        XCTAssertEqual(messenger.messages.count, 2)
        XCTAssertEqual(try Database(paths.database).query("SELECT count(*) AS count FROM temp_spikes")[0]["count"], .number(3))
    }
}

final class ProcessTests: TemporaryTest {
    func testArgumentsAreNotInterpretedAsShell() throws {
        let text = "one ' two; $(touch nope) & three"
        let result = try ProcessRunner().run(Invocation(executable: "/bin/echo", arguments: [text], directory: directory))
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.output, text + "\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("nope").path))
    }
    func testLargeOutputAndExitStatus() throws {
        let result = try ProcessRunner().run(Invocation(executable: "/bin/sh", arguments: ["-c", "i=0; while [ $i -lt 20000 ]; do echo output; i=$((i+1)); done; exit 7"], timeout: 10))
        XCTAssertEqual(result.status, 7)
        XCTAssertGreaterThan(result.output.utf8.count, 100000)
    }
    func testTimeoutKillsDescendants() throws {
        let marker = directory.appendingPathComponent("survived")
        let result = try ProcessRunner().run(Invocation(executable: "/bin/sh", arguments: ["-c", "(sleep 1; echo survived > \"$1\") & wait", "test", marker.path], timeout: 0.1))
        XCTAssertEqual(result.status, 124)
        XCTAssertTrue(result.timedOut)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testCommandFoundOnPathLocatesCheckoutFromAnotherFolder() throws {
        let bin = directory.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("herd"), withDestinationURL: repository.appendingPathComponent(".build/debug/herd"))
        // env passes the bare name as argv[0], as a shell does.
        let result = try ProcessRunner(environment: ["HOME": directory.path]).run(
            Invocation(executable: "/usr/bin/env", arguments: ["PATH=\(bin.path)", "herd", "check", "config"], directory: directory, timeout: 5))
        XCTAssertTrue(result.output.contains("Configuration not found"), result.output)
    }
}
