import XCTest
import CProcess
@testable import HerdOfMacsCore

final class AuthRestartTests: TemporaryTest {
    func testExplicitReferenceOverridesSavedChoiceWithoutChangingIt() throws {
        for saved in [nil, "saved::ACCOUNT"] as [String?] {
            let secrets = RestartSecrets()
            var sends = 0
            let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"), secrets: secrets,
                promptPassword: { _ in XCTFail("Explicit reference prompted"); return "" },
                send: { _, input, _ in
                    sends += 1
                    let plist = try? PropertyListSerialization.propertyList(from: input, format: nil) as? [String: String]
                    XCTAssertEqual(plist?["Password"], secrets.password)
                    return 0
                })
            try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: saved))
            _ = try restart.run(host: "macmini.local", passwordSecret: "other::ACCOUNT")
            XCTAssertEqual(secrets.arguments.last, "other::ACCOUNT")
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(try restart.targets().first?.passwordSecret, saved)
            secrets.fail = true
            XCTAssertThrowsError(try restart.run(host: "macmini.local", passwordSecret: "other::ACCOUNT"))
            XCTAssertEqual(sends, 1)
        }
    }

    func testInvalidReferenceOverridesHaveNoSideEffects() throws {
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"), secrets: secrets,
            promptPassword: { _ in XCTFail("Invalid reference prompted"); return "" },
            send: { _, _, _ in XCTFail("Invalid reference reached SSH"); return 0 })
        for reference in ["", "plain password", "$(id)"] {
            XCTAssertThrowsError(try restart.run(host: "macmini.local", passwordSecret: reference, dryRun: true))
        }
        XCTAssertThrowsError(try restart.run(passwordSecret: "other::ACCOUNT"))
        XCTAssertEqual(secrets.calls, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testCLIExplicitReferenceWorksForSetupAndRestart() throws {
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"))
        try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        let before = readText(restart.hostsFile)
        let runner = ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path])
        for arguments in [["add", "machine", "admin@macmini.local", "--rebootable"], ["reboot", "macmini.local"]] {
            let result = try runner.run(Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path,
                arguments: arguments + ["--password-secret", "other::ACCOUNT", "--dry-run"]))
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains("other::ACCOUNT"), result.output)
        }
        XCTAssertEqual(readText(restart.hostsFile), before)
    }

    func testConnectUsesTheSavedAccountAndRejectsUnsafeHosts() throws {
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"))
        try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        for (destination, url) in [("MacMini.local", "vnc://admin@MacMini.local"), ("guest@macmini.local", "vnc://guest@macmini.local"),
                                   ("other.local:5901", "vnc://other.local:5901"), ("fe80::1", "vnc://[fe80::1]")] {
            XCTAssertEqual(try restart.screenSharingURL(destination), url)
        }
        for destination in ["", "-a", "a@b@c", "@macmini.local", "user:secret@macmini.local", "host/path", "host name"] {
            XCTAssertThrowsError(try restart.screenSharingURL(destination), destination)
        }
        #if os(macOS)
        // The runner searches ~/.local/bin first, so this stub replaces /usr/bin/open.
        let stub = directory.appendingPathComponent(".local/bin/open")
        try atomicWrite("#!/bin/sh\necho \"$@\" > \"$HOME/opened\"\n", to: stub)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stub.path)
        let result = try ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path]).run(
            Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path, arguments: ["connect", "macmini.local"]))
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(readText(directory.appendingPathComponent("opened")), "vnc://admin@macmini.local\n")
        #endif
    }

    func testRebootWithoutMachinesOrATerminalFailsBeforeReadingSecrets() throws {
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"), secrets: secrets, send: { _, _, _ in
            XCTFail("Choosing a machine must not connect"); return 0
        })
        XCTAssertThrowsError(try restart.run()) { XCTAssertTrue(String(describing: $0).contains("No machines are configured")) }
        XCTAssertEqual(secrets.calls, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testInterruptingTheMachinePromptExits() throws {
        try AuthRestart(paths: paths, settings: try Settings.parse("{}")).remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        var master: Int32 = -1, terminal: Int32 = -1
        XCTAssertEqual(openpty(&master, &terminal, nil, nil, nil), 0)
        defer { close(master); close(terminal) }
        let process = Process(), errors = Pipe()
        process.executableURL = repository.appendingPathComponent(".build/debug/herd")
        process.arguments = ["reboot", "machine"]
        process.environment = ["HOME": directory.path, "HERDOFMACS_DIR": repository.path]
        process.standardInput = FileHandle(fileDescriptor: terminal, closeOnDealloc: false)
        process.standardError = errors
        try process.run()
        let reader = errors.fileHandleForReading
        var output = ""
        while !output.contains("cancel: ") {
            let data = reader.availableData
            guard !data.isEmpty else { return XCTFail("No prompt: \(output)") }
            output += String(decoding: data, as: UTF8.self)
        }
        process.interrupt()
        let deadline = Date().addingTimeInterval(5)
        while process.isRunning, Date() < deadline { usleep(20_000) }
        if process.isRunning { process.terminate(); return XCTFail("The prompt ignored an interrupt") }
        XCTAssertEqual(process.terminationStatus, 1)
        XCTAssertTrue(String(decoding: reader.readDataToEndOfFile(), as: UTF8.self).contains("Cancelled; nothing was done"))
    }

    func restartSettings() throws -> Settings {
        let settings = try Settings.parse("""
        authrestart:
          dotsecenv_config: ~/vault config
          dotsecenv_vault: ~/encrypted vault
          gpg_home: ~/gpg
        """)
        try AuthRestart(paths: paths, settings: settings).remember(.init(host: "macmini.local", user: "admin", passwordSecret: "macmini::PASSWORD"))
        return settings
    }

    func testMissingReferencePromptsWithoutReadingTheVault() throws {
        let settings = try Settings.parse("{}")
        let secrets = RestartSecrets()
        let password = " manual &<password> "
        var prompts = 0, sends = 0
        let restart = AuthRestart(paths: paths, settings: settings, secrets: secrets, promptPassword: { destination in
            prompts += 1
            XCTAssertEqual(destination, "admin@macmini.local")
            return password
        }, send: { arguments, input, _ in
            sends += 1
            let plist = try? PropertyListSerialization.propertyList(from: input, format: nil) as? [String: String]
            XCTAssertEqual(plist, ["Username": "admin", "Password": password])
            XCTAssertFalse(arguments.joined().contains(password))
            return 0
        })
        try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        XCTAssertNil(try restart.targets().first?.passwordSecret)
        _ = try restart.run(host: "macmini.local", dryRun: true)
        XCTAssertEqual(prompts, 0)
        _ = try restart.run(host: "macmini.local")
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(secrets.calls, 0)
        XCTAssertFalse(readText(restart.hostsFile).contains(password))
    }

    func testDefaultVaultFollowsTheConfigurationDirectory() throws {
        for config in [directory.appendingPathComponent(".config/herdofmacs"), directory.appendingPathComponent("custom config")] {
            let selectedPaths = try Paths(environment: ["HOME": directory.path, "HERDOFMACS_CONFIG_DIR": config.path], repository: repository)
            let secrets = RestartSecrets()
            let restart = AuthRestart(paths: selectedPaths, settings: try Settings.parse("{}"), secrets: secrets,
                                      send: { _, _, _ in 0 })
            try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: "authrestart::MACMINI.LOCAL"))
            _ = try restart.run(host: "macmini.local")
            XCTAssertEqual(secrets.arguments, ["--no-pinentry", "--config", directory.path + "/.config/dotsecenv/config",
                                             "--vault", config.appendingPathComponent("vault").path,
                                             "secret", "get", "--", "authrestart::MACMINI.LOCAL"])
        }
    }

    func testCancelledPromptDoesNotConnectOrRecordRestart() throws {
        let settings = try Settings.parse("{}")
        let restart = AuthRestart(paths: paths, settings: settings, promptPassword: { _ in
            throw VitalsError("cancelled")
        }, send: { _, _, _ in
            XCTFail("Cancelled prompt reached SSH"); return 0
        })
        try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        XCTAssertNil(try restart.targets().first?.lastRestart)
    }

    func testUnattendedRestartWithoutReferenceFailsBeforeSSH() throws {
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"))
        try restart.remember(.init(host: "macmini.local", user: "admin", passwordSecret: nil))
        let result = try ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path]).run(
            Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path,
                       arguments: ["reboot", "machine", "macmini.local"], timeout: 5))
        XCTAssertEqual(result.status, 1, result.output)
        XCTAssertFalse(result.timedOut)
        XCTAssertTrue(result.output.contains("terminal is required"), result.output)
        XCTAssertTrue(result.output.contains("--password-secret"))
        XCTAssertNil(try restart.targets().first?.lastRestart)
    }

    func testInvalidTargetsAreRejected() {
        for host in ["-oProxyCommand=bad", "host;id", "../host", "", "user@host"] {
            XCTAssertThrowsError(try AuthRestart.validateHost(host))
        }
        for user in ["root", "admin;id", "", "-ladmin"] {
            XCTAssertThrowsError(try AuthRestart.validateUser(user))
        }
        for reference in ["", "plaintext password", "$(id)"] {
            XCTAssertThrowsError(try Settings.validateSecretReference(reference))
        }
    }

    func testRestartSendsEscapedPlistOnlyThroughStdin() throws {
        let secrets = RestartSecrets()
        var sends = 0
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets, send: { args, input, home in
            sends += 1
            XCTAssertEqual(home.path, self.directory.path)
            let plist = try? PropertyListSerialization.propertyList(from: input, format: nil) as? [String: String]
            XCTAssertEqual(plist, ["Username": "admin", "Password": secrets.password])
            XCTAssertEqual(args.suffix(3), ["--", "macmini.local", "sudo -n /usr/bin/fdesetup authrestart -inputplist"])
            XCTAssertEqual(Array(args.prefix(5)), ["-F", "/dev/null", "-T", "-S", "none"])
            XCTAssertTrue(args.contains("StrictHostKeyChecking=yes"))
            XCTAssertTrue(args.contains("BatchMode=yes"))
            XCTAssertTrue(args.contains("IdentitiesOnly=yes"))
            XCTAssertTrue(args.contains("PreferredAuthentications=publickey"))
            XCTAssertTrue(args.contains(self.directory.path + "/.config/herdofmacs/authrestart-keys/macmini.local/id_ed25519"))
            XCTAssertFalse(args.joined().contains(secrets.password))
            XCTAssertTrue(JobLock.isHeld(self.paths.config.appendingPathComponent("authrestart.lock")))
            return 0
        })
        XCTAssertTrue(try restart.run(host: "macmini.local").contains("accepted"))
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(secrets.calls, 1)
        XCTAssertEqual(secrets.arguments, ["--no-pinentry", "--config", directory.path + "/vault config",
                                         "--vault", directory.path + "/encrypted vault", "secret", "get", "--", "macmini::PASSWORD"])
        XCTAssertEqual(secrets.gpgHome, directory.path + "/gpg")
        XCTAssertFalse(JobLock.isHeld(paths.config.appendingPathComponent("authrestart.lock")))
    }

    func testDryRunDoesNotReadSecretsConnectOrCreateState() throws {
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets, send: { _, _, _ in
            XCTFail("Dry run opened SSH"); return 0
        })
        XCTAssertTrue(try restart.run(host: "macmini.local", dryRun: true).contains("macmini.local"))
        XCTAssertEqual(secrets.calls, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: paths.config.path), ["authrestart-hosts.json"])
    }

    func testFailedDeliveryIsNeverRetriedOrReportedAsSuccess() throws {
        for status: Int32 in [1, 124, 255, -32] {
            let secrets = RestartSecrets()
            var sends = 0
            let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets, send: { _, _, _ in
                sends += 1; return status
            })
            XCTAssertThrowsError(try restart.run(host: "macmini.local")) { error in
                XCTAssertFalse(String(describing: error).contains(secrets.password))
                XCTAssertTrue(String(describing: error).contains("not confirmed"))
            }
            XCTAssertEqual(sends, 1)
            XCTAssertEqual(secrets.calls, 1)
        }
    }

    func testInvalidPasswordNeverReachesSSH() throws {
        for password in ["", "bad\0password", "bad\u{1}password", String(repeating: "a", count: 16385)] {
            let secrets = RestartSecrets(); secrets.password = password
            let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets, send: { _, _, _ in
                XCTFail("Invalid password reached SSH"); return 0
            })
            XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        }
    }

    func testSecretFailureNeverOpensSSH() throws {
        let secrets = RestartSecrets(); secrets.fail = true
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets, promptPassword: { _ in
            XCTFail("A failed vault lookup must not prompt"); return ""
        }, send: { _, _, _ in
            XCTFail("Failed lookup reached SSH"); return 0
        })
        XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        XCTAssertEqual(secrets.calls, 1)
    }

    func testConcurrentRestartIsRejectedBeforeReadingPassword() throws {
        let lock = try JobLock(paths.config.appendingPathComponent("authrestart.lock"))
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets)
        XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        XCTAssertEqual(secrets.calls, 0)
        withExtendedLifetime(lock) {}
    }

    func testMissingConfigurationNeverReadsSecrets() throws {
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"), secrets: secrets)
        XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        XCTAssertEqual(secrets.calls, 0)
    }

    func testRestartRecordsTheAcceptedHostAndKeepsOtherTargets() throws {
        let settings = try restartSettings()
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: settings, secrets: secrets, send: { _, _, _ in 0 })
        try restart.remember(.init(host: "second.local", user: "other", passwordSecret: "other::PASSWORD"))
        _ = try restart.run(host: "MACMINI.LOCAL")
        XCTAssertEqual(secrets.calls, 1)
        XCTAssertEqual(try restart.targets().count, 2)
        XCTAssertNotNil(try restart.targets().first { $0.host == "macmini.local" }?.lastRestart)
        XCTAssertNil(try restart.targets().first { $0.host == "second.local" }?.lastRestart)
        XCTAssertFalse(readText(restart.hostsFile).contains(secrets.password))
    }

    func testRebootAsksWhichMachineWhenNoneIsGiven() throws {
        var hosts: [String] = []
        var restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: RestartSecrets(), send: { arguments, _, _ in
            hosts.append(arguments[arguments.count - 2]); return 0
        })
        try restart.remember(.init(host: "second.local", user: "other", passwordSecret: "other::PASSWORD"))
        restart.chooseMachine = { targets in
            XCTAssertEqual(targets.map(\.host), ["macmini.local", "second.local"])
            return "second.local"
        }
        _ = try restart.run()
        XCTAssertEqual(hosts, ["second.local"])
        restart.chooseMachine = { _ in throw VitalsError("cancelled") }
        XCTAssertThrowsError(try restart.run())
        XCTAssertEqual(hosts, ["second.local"])
    }

    func testMachinePromptAcceptsANumberOrNameAndCancelsOnEnter() throws {
        let targets = ["b.local", "a.local"].map { AuthRestart.Target(host: $0, user: "admin", passwordSecret: nil) }
        for (answer, expected) in [("1", "a.local"), ("2", "b.local"), ("B.local", "b.local"), ("", nil), ("0", nil), ("3", nil), ("c.local", nil)] as [(String, String?)] {
            var master: Int32 = -1, terminal: Int32 = -1
            XCTAssertEqual(openpty(&master, &terminal, nil, nil, nil), 0)
            defer { close(master); close(terminal) }
            let bytes = Array((answer + "\n").utf8)
            XCTAssertEqual(write(master, bytes, bytes.count), bytes.count)
            if let expected { XCTAssertEqual(try promptForMachine(targets, input: terminal), expected) }
            else { XCTAssertThrowsError(try promptForMachine(targets, input: terminal), answer) }
        }
        XCTAssertThrowsError(try promptForMachine([])) { XCTAssertTrue(String(describing: $0).contains("herd add machine user@host --rebootable")) }
        let pipe = Pipe()
        XCTAssertThrowsError(try promptForMachine(targets, input: pipe.fileHandleForReading.fileDescriptor)) {
            XCTAssertTrue(String(describing: $0).contains("Name the machine. Configured: a.local, b.local"))
        }
    }

    func testRebootAndAddTakeTheMachineAndNamedOptions() throws {
        func parse(_ line: String) throws -> (String, Command.Arguments) {
            guard case .command(let command, let rest) = Command.match(line.components(separatedBy: " ")) else { throw VitalsError(line) }
            return (command.name, try command.parse(rest))
        }
        let (reboot, given) = try parse("reboot mini.local --password-secret a::B")
        XCTAssertEqual(reboot, "reboot machine")
        XCTAssertEqual(given.operands, ["mini.local"])
        XCTAssertEqual(given["--password-secret"], "a::B")
        XCTAssertEqual(try parse("reboot machine").1.operands, [])
        XCTAssertEqual(try parse("add machine admin@mini --rebootable --password-secret --dry-run").1["--password-secret"], "")
        XCTAssertEqual(try parse("add admin@mini --password-secret a::B --rebootable").1["--password-secret"], "a::B")
        for refused in ["reboot setup admin@mini", "reboot --machine mini", "reboot a b", "reboot mini --password-secret", "reboot mini --force",
                        "add machine admin@mini", "add machine --rebootable", "add a@b --rebootable --rebootable"] {
            XCTAssertThrowsError(try parse(refused), refused)
        }
    }

    func testCorruptHostHistoryIsPreservedBeforeCredentialsAreRead() throws {
        let secrets = RestartSecrets()
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: secrets)
        try atomicWrite("broken JSON", to: restart.hostsFile)
        XCTAssertThrowsError(try restart.run(host: "macmini.local"))
        XCTAssertEqual(secrets.calls, 0)
        XCTAssertEqual(readText(restart.hostsFile), "broken JSON")
    }

    func testSSHOptionsDisableInteractiveAuthenticationAndConnectionReuse() throws {
        var arguments: [String] = []
        let restart = AuthRestart(paths: paths, settings: try restartSettings(), secrets: RestartSecrets(), send: { args, _, _ in
            arguments = args; return 0
        })
        _ = try restart.run(host: "macmini.local")
        let config = try ProcessRunner().output("/usr/bin/ssh", ["-G"] + arguments)
        for line in ["batchmode yes", "stricthostkeychecking true", "identitiesonly yes",
                     "preferredauthentications publickey", "requesttty false", "controlmaster false",
                     "updatehostkeys false", "connectionattempts 1", "hostname macmini.local", "user admin"] {
            XCTAssertTrue(config.components(separatedBy: "\n").contains(line), line)
        }
        XCTAssertFalse(config.components(separatedBy: "\n").contains { $0.hasPrefix("controlpath ") })
        // A missing -i file must not enable OpenSSH's default identities.
        XCTAssertEqual(config.components(separatedBy: "\n").filter { $0.hasPrefix("identityfile ") }, ["identityfile none"])
        let key = paths.config.appendingPathComponent("authrestart-keys/macmini.local/id_ed25519")
        try atomicWrite("synthetic fixture", to: key)
        let configured = try ProcessRunner().output("/usr/bin/ssh", ["-G"] + arguments)
        XCTAssertEqual(configured.components(separatedBy: "\n").filter { $0.hasPrefix("identityfile ") },
                       ["identityfile none", "identityfile \(key.path)"])
    }
}

final class SavedMachinesTests: TemporaryTest {
    func testListShowsLoginsRebootAccessAndWhereThePasswordIs() throws {
        let secrets = RestartSecrets(); secrets.password = "authrestart::MINI.LOCAL\nother::NAME"
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"), secrets: secrets)
        func list(_ answered: [String] = []) throws -> String { try SavedMachines(restart: restart, answered: answered).list() }
        XCTAssertTrue(try list().contains("herd add machine"))
        XCTAssertEqual(try list(["build-box"]), "Used with --machine, not added: build-box")
        for (host, secret) in [("mini.local", "authrestart::MINI.LOCAL"), ("old.local", "authrestart::OLD.LOCAL"), ("asks.local", nil), ("studio.local", nil)] {
            try restart.remember(.init(host: host, user: "admin", passwordSecret: secret, lastRestart: host == "mini.local" ? Date(timeIntervalSince1970: 0) : nil))
            if host != "studio.local" { try atomicWrite("synthetic", to: restart.keyFile(host)) }
        }
        XCTAssertEqual(try list(["Mini.local", "build-box"]), """
            admin@asks.local
              login     not checked; try herd list sessions --machine asks.local
              reboot    yes, past FileVault
              password  asked at each reboot

            admin@mini.local
              login     yes
              reboot    yes, past FileVault · last accepted \(stamp(Date(timeIntervalSince1970: 0)))
              password  ~/.config/herdofmacs/vault · authrestart::MINI.LOCAL

            admin@old.local
              login     not checked; try herd list sessions --machine old.local
              reboot    yes, past FileVault
              password  ~/.config/herdofmacs/vault · authrestart::OLD.LOCAL · missing from this vault

            admin@studio.local
              login     not checked; try herd list sessions --machine studio.local
              reboot    no

            Used with --machine, not added: build-box
            """)
        XCTAssertEqual(secrets.arguments.suffix(2), ["secret", "get"], "no value is read")
        secrets.fail = true
        XCTAssertTrue(try list().contains("the vault cannot be read: Synthetic vault failure"))
    }
}

private final class RestartSecrets: SecretCapturing {
    var password = " &<>\"' café\t\n "
    var calls = 0
    var arguments: [String] = []
    var gpgHome = ""
    var fail = false
    func capture(arguments: [String], home: URL, gpgHome: String) throws -> String {
        calls += 1
        self.arguments = arguments; self.gpgHome = gpgHome
        if fail { throw VitalsError("Synthetic vault failure") }
        return password + "\n"
    }
}

final class SecretInputTests: TemporaryTest {
    func testEmptyAndLargeInputAreDeliveredCompletely() {
        let process = SecretInputProcess(environment: [:], executable: "/bin/sh", timeout: 15)
        for size in [0, 512 * 1024] {
            XCTAssertEqual(process.send(arguments: ["-c", "[ \"$(wc -c)\" -eq \"$1\" ]", "test", String(size)],
                                        input: Data(repeating: 65, count: size), home: directory), 0, "Delivery of \(size) bytes")
        }
    }

    func testInputEndsAtEOFAndOutputIsDiscardedWithoutFiles() throws {
        let process = SecretInputProcess(environment: [:], executable: "/bin/sh", timeout: 2)
        let script = "value=$(cat); [ \"$value\" = 'synthetic input' ] || exit 7; printf '%s' \"$value\"; printf '%s' \"$value\" >&2"
        XCTAssertEqual(process.send(arguments: ["-c", script], input: Data("synthetic input".utf8), home: directory), 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testEarlyExitDoesNotRaiseSIGPIPEOrSucceedWithUnsentInput() {
        let process = SecretInputProcess(environment: [:], executable: "/bin/sh", timeout: 2)
        XCTAssertNotEqual(process.send(arguments: ["-c", "exit 0"], input: Data(repeating: 65, count: 4 * 1024 * 1024), home: directory), 0)
    }

    func testTimeoutKillsDescendants() throws {
        let process = SecretInputProcess(environment: [:], executable: "/bin/sh", timeout: 0.1)
        let marker = directory.appendingPathComponent("survived")
        XCTAssertEqual(process.send(arguments: ["-c", "(sleep 1; touch \"$1\") & wait", "test", marker.path],
                                    input: Data(repeating: 65, count: 4 * 1024 * 1024), home: directory), 124)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testChildExitStatusIsPreserved() {
        let process = SecretInputProcess(environment: [:], executable: "/bin/sh", timeout: 2)
        XCTAssertEqual(process.send(arguments: ["-c", "cat >/dev/null; exit 23"], input: Data("fixture".utf8), home: directory), 23)
    }
}
