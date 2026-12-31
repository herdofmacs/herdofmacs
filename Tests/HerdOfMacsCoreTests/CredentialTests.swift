import XCTest
import CProcess
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HerdOfMacsCore

private final class FakeSecrets: SecretCapturing {
    var values = ["123:fake_TEST\n", "-1001234567890\n"]
    var calls: [([String], URL, String)] = []
    func capture(arguments: [String], home: URL, gpgHome: String) throws -> String {
        calls.append((arguments, home, gpgHome))
        return values.removeFirst()
    }
}

final class CredentialTests: TemporaryTest {
    func testReloadReadsCurrentReferencesAndChecksTokenBeforeUse() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TelegramURLProtocol.self]
        let session = URLSession(configuration: config)
        defer { TelegramURLProtocol.handler = nil }
        let process = FakeSecrets()
        try atomicWrite("telegram: {token_secret: home::BOT, chat_id_secret: home::CHAT}", to: paths.config.appendingPathComponent("config.yaml"))
        var methods: [String] = []
        TelegramURLProtocol.handler = { request in
            methods.append(request.url!.lastPathComponent)
            return (401, Data())
        }
        func reload() async throws -> Telegram {
            try await Telegram.reloaded(paths, botID: "123", session: session, process: process)
        }
        do { _ = try await reload(); XCTFail() }
        catch let error as Telegram.Rejection { XCTAssertEqual(error.status, 401) }
        XCTAssertEqual(process.calls.map { $0.0.last }, ["home::BOT", "home::CHAT"])
        process.values = ["456:other\n", "7\n"]
        do { _ = try await reload(); XCTFail() }
        catch let error as VitalsError { XCTAssertEqual(error.description, "The token belongs to a different bot") }
        process.values = ["123:replacement\n", "7\n"]
        TelegramURLProtocol.handler = { request in
            methods.append(request.url!.lastPathComponent)
            XCTAssertTrue(request.url!.path.hasPrefix("/bot123:replacement/"))
            switch request.url!.lastPathComponent {
            case "getMe": return (200, Data(#"{"ok":true,"result":{"id":123,"is_bot":true}}"#.utf8))
            case "getUpdates": return (200, Data(#"{"ok":true,"result":[{"update_id":15,"message":{"chat":{"id":7},"text":"/help"}}]}"#.utf8))
            default: return (200, Data(#"{"ok":true,"result":true}"#.utf8))
            }
        }
        let file = directory.appendingPathComponent("offset")
        try atomicWrite("15\n", to: file)
        let loop = try BotLoop(transport: FakeBot(), offsetFile: file, reload: reload) { command, _ in
            BotReply(text: command.name)
        }
        mv_request_reload(SIGHUP)
        try await loop.poll()
        XCTAssertEqual(methods, ["getMe", "getMe", "getUpdates", "sendChatAction", "sendMessage"])
        XCTAssertEqual(readText(file), "16\n")
    }

    func testDefaultReferencesAndDeterministicPaths() throws {
        let process = FakeSecrets()
        let result = try Credentials.load(paths, settings: Settings.parse("{}"), process: process)
        XCTAssertEqual(result.token, "123:fake_TEST")
        XCTAssertEqual(result.chatID, "-1001234567890")
        for (index, name) in ["TELEGRAM_TOKEN", "TELEGRAM_CHAT_ID"].enumerated() {
            XCTAssertEqual(process.calls[index].0, ["--no-pinentry", "--config", directory.path + "/.config/dotsecenv/config", "secret", "get", "--", "herdofmacs::" + name])
            XCTAssertEqual(process.calls[index].1.path, directory.path)
            XCTAssertEqual(process.calls[index].2, directory.path + "/.gnupg")
        }
    }

    func testCustomReferencesAndPathsWithSpaces() throws {
        let settings = try Settings.parse("""
        telegram:
          token_secret: home::BOT
          chat_id_secret: home::CHAT
          dotsecenv_config: ~/my vault/config
          dotsecenv_vault: /absolute path/vault
          gpg_home: ~/my keys
        """)
        let process = FakeSecrets()
        _ = try Credentials.load(paths, settings: settings, process: process)
        XCTAssertEqual(process.calls[0].0, ["--no-pinentry", "--config", directory.path + "/my vault/config", "--vault", "/absolute path/vault", "secret", "get", "--", "home::BOT"])
        XCTAssertEqual(process.calls[1].0.last, "home::CHAT")
        XCTAssertEqual(process.calls[0].2, directory.path + "/my keys")
    }

    func testInvalidValuesFailWithoutDisclosingThem() throws {
        for values in [["not-a-token", "42"], ["123:fake", "@someone"], ["123:fake", "0"],
                       ["123:fake", "0042"], ["123:fake", "9223372036854775808"],
                       ["123:fake\n\n", "42"], ["123:fake", "42\nINJECTED"]] {
            let process = FakeSecrets(); process.values = values
            XCTAssertThrowsError(try Credentials.load(paths, settings: Settings.parse("{}"), process: process)) { error in
                XCTAssertEqual(String(describing: error), "dotsecenv returned an invalid Telegram token or numeric chat ID; check the configured secret references")
            }
        }
        for yaml in ["telegram: {token_secret: ''}", "telegram: {token_secret: '$(command)'}",
                     "telegram: {token_secret: '123:accidentally_pasted_token'}", "telegram: {chat_id_secret: '42'}",
                     "telegram: {dotsecenv_config: relative/config}", "telegram: {gpg_home: '~someone/.gnupg'}"] {
            XCTAssertThrowsError(try Settings.parse(yaml))
        }
    }

    func testProblemSaysWhyTheSecretsCannotBeRead() throws {
        func problem(_ status: Int, _ yaml: String = "{}") throws -> String? {
            let script = directory.appendingPathComponent("dotsecenv\(status)")
            try atomicWrite("#!/bin/sh\necho PRIVATE\nexit \(status)\n", to: script)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
            return Credentials.problem(paths, settings: try Settings.parse(yaml), process: SecretProcess(executable: script.path))
        }
        XCTAssertEqual(try problem(4), "GPG key is locked or missing · unlock: herd unlock credentials")
        XCTAssertEqual(try problem(3), "dotsecenv: vault or secret unavailable")
        XCTAssertEqual(try problem(0), "dotsecenv returned an invalid Telegram token or numeric chat ID; check the configured secret references")
        let process = FakeSecrets(); process.values = ["123:fake", "42"]
        XCTAssertNil(Credentials.problem(paths, settings: try Settings.parse("{}"), process: process))
    }

    /// The folder, config, vault and keyring decide which key GPG asks for, so they must be the ones the jobs use.
    func testUnlockReadsWhatTheJobsReadAndOnlyAllowsThePassphrasePrompt() throws {
        let script = directory.appendingPathComponent("dotsecenv"), calls = directory.appendingPathComponent("calls")
        try atomicWrite("""
        #!/bin/sh
        echo "$PWD|$GNUPGHOME|$*" >> '\(calls.path)'
        case "$*" in *BOT) echo 123:fake ;; *) echo 42 ;; esac
        """, to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let settings = try Settings.parse("telegram: {token_secret: a::BOT, chat_id_secret: a::CHAT, dotsecenv_config: ~/cfg, dotsecenv_vault: /the/vault, gpg_home: ~/keys}")
        let process = SecretProcess(executable: script.path)
        try Credentials.unlock(paths, settings: settings, process: process)
        let unlock = readText(calls)
        try FileManager.default.removeItem(at: calls)
        _ = try Credentials.load(paths, settings: settings, process: process)
        let job = readText(calls)
        XCTAssertEqual(job.components(separatedBy: "--no-pinentry ").count, 3)
        XCTAssertEqual(unlock, job.replacingOccurrences(of: "--no-pinentry ", with: ""))
        let sources = Credentials.sources(paths, settings: settings)
        for text in ["a::BOT", "a::CHAT", "/the/vault", directory.path + "/cfg", directory.path + "/keys"] { XCTAssertTrue(sources.contains(text), sources) }
    }

    func testMissingVaultDoesNotFallBackToLegacyFileOrExports() throws {
        try atomicWrite("TELEGRAM_TOKEN=123:legacy\nTELEGRAM_CHAT_ID=42", to: paths.config.appendingPathComponent("secrets"))
        let process = SecretProcess(environment: ["TELEGRAM_TOKEN": "123:exported", "TELEGRAM_CHAT_ID": "42"], executable: "/nonexistent/dotsecenv")
        XCTAssertThrowsError(try Credentials.load(paths, settings: Settings.parse("{}"), process: process)) { error in
            XCTAssertFalse(String(describing: error).contains("legacy"))
            XCTAssertFalse(String(describing: error).contains("exported"))
        }
        let runner = ProcessRunner(environment: ["TELEGRAM_TOKEN": "123:exported", "TELEGRAM_CHAT_ID": "42"])
        XCTAssertNil(runner.environment["TELEGRAM_TOKEN"])
        XCTAssertNil(runner.environment["TELEGRAM_CHAT_ID"])
    }

    func testRunnerPutsPnpmGlobalBinOnPath() {
        let runner = ProcessRunner(environment: ["HOME": "/Users/test", "PATH": "/usr/bin:/bin"])
        XCTAssertEqual(runner.environment["PNPM_HOME"], "/Users/test/Library/pnpm")
        XCTAssertTrue(runner.environment["PATH"]!.split(separator: ":").contains("/Users/test/Library/pnpm/bin"))
        let custom = ProcessRunner(environment: ["HOME": "/Users/test", "PNPM_HOME": "/opt/pnpm"])
        XCTAssertEqual(custom.environment["PNPM_HOME"], "/opt/pnpm")
        XCTAssertTrue(custom.environment["PATH"]!.split(separator: ":").contains("/opt/pnpm/bin"))
    }

    func testRunnerSkipsTopgradeMajorReleasePrompt() {
        XCTAssertEqual(ProcessRunner(environment: [:]).environment["TOPGRADE_SKIP_BRKC_NOTIFY"], "true")
    }

    func testCaptureSeparatesStderrAndKeepsPlaintextOffDisk() throws {
        let process = SecretProcess(environment: ["TMPDIR": directory.path + "/does-not-exist"], executable: "/bin/sh")
        let value = try process.capture(arguments: ["-c", "printf '123:fake'; printf 'PRIVATE_DIAGNOSTIC' >&2"], home: directory, gpgHome: directory.path)
        XCTAssertEqual(value, "123:fake")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testCaptureRedactsAllFailureOutput() throws {
        let process = SecretProcess(environment: [:], executable: "/bin/sh")
        for status in [1, 2, 3, 4, 5, 6, 7, 8, 9] {
            XCTAssertThrowsError(try process.capture(arguments: ["-c", "printf 'PRIVATE_STDOUT'; printf 'PRIVATE_STDERR' >&2; exit \(status)"], home: directory, gpgHome: directory.path)) { error in
                XCTAssertFalse(String(describing: error).contains("PRIVATE"))
                if status == 4 { XCTAssertTrue(String(describing: error).contains("unlock")) }
            }
        }
    }

    func testCaptureBoundsOutputAndRejectsInvalidUTF8() throws {
        let process = SecretProcess(environment: [:], executable: "/bin/sh", timeout: 2)
        for script in ["while :; do printf 'TOO_MUCH_PRIVATE_OUTPUT'; done", "printf '\\377'"] {
            XCTAssertThrowsError(try process.capture(arguments: ["-c", script], home: directory, gpgHome: directory.path)) { error in
                XCTAssertFalse(String(describing: error).contains("PRIVATE"))
            }
        }
    }

    func testCaptureTimeoutKillsDescendantsEvenWhenParentExits() throws {
        let process = SecretProcess(environment: [:], executable: "/bin/sh", timeout: 0.1)
        let marker = directory.appendingPathComponent("survived")
        let start = Date()
        XCTAssertThrowsError(try process.capture(arguments: ["-c", "(sleep 1; echo survived > \"$1\") & exit 0", "test", marker.path], home: directory, gpgHome: directory.path)) { error in
            XCTAssertTrue(String(describing: error).contains("timed out"))
        }
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
        Thread.sleep(forTimeInterval: 1.1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testInstallerChecksCredentialsBeforeAnyMutationAndDryRunSkipsLookup() throws {
        let runner = RecordingRunner()
        var lookups = 0
        var installer = Installer(paths: paths, settings: try Settings.parse("{}"), runner: runner,
                                  validatePlatform: {}, checkCredentials: { _, _ in
            lookups += 1; throw VitalsError("GPG locked")
        })
        XCTAssertThrowsError(try installer.run())
        XCTAssertEqual(lookups, 1)
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        installer.dryRun = true
        try installer.run()
        XCTAssertEqual(lookups, 1)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }
}

final class DotsecenvIntegrationTests: TemporaryTest {
    func testEncryptedVaultRoundTripRotationMissingSecretAndLockedAgent() throws {
        guard let binary = ProcessInfo.processInfo.environment["HERDOFMACS_TEST_DOTSECENV"] else {
            throw XCTSkip("Set HERDOFMACS_TEST_DOTSECENV to run against a real dotsecenv binary; CI enables this on Linux.")
        }
        // Never touch the user's keyring, vault, config, or Telegram account.
        // GPG agent socket paths must fit macOS's Unix socket path limit.
        let gpgHome = URL(fileURLWithPath: "/tmp").appendingPathComponent("herd-gpg-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: gpgHome, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let environment = ["HOME": directory.path, "GNUPGHOME": gpgHome.path,
                           "XDG_CONFIG_HOME": directory.appendingPathComponent("config").path,
                           "XDG_DATA_HOME": directory.appendingPathComponent("data").path,
                           "PATH": "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"]
        let runner = ProcessRunner(environment: environment)
        defer {
            _ = try? runner.output("gpgconf", ["--kill", "all"])
            try? FileManager.default.removeItem(at: gpgHome)
        }
        _ = try runner.output("gpg", ["--batch", "--pinentry-mode", "loopback", "--passphrase", "fixture-only-passphrase",
                                      "--quick-generate-key", "HerdOfMacs Test <herdofmacs@example.invalid>", "nistp384", "sign,cert", "0"], timeout: 120)
        let keys = try runner.output("gpg", ["--batch", "--with-colons", "--list-secret-keys"])
        let fingerprint = try XCTUnwrap(keys.split(separator: "\n").first { $0.hasPrefix("fpr:") }?.split(separator: ":", omittingEmptySubsequences: false)[9]).description
        _ = try runner.output("gpg", ["--batch", "--pinentry-mode", "loopback", "--passphrase", "fixture-only-passphrase",
                                      "--quick-add-key", fingerprint, "nistp384", "encrypt", "0"], timeout: 120)
        // Warm only this fixture's agent. Production never handles passphrases.
        _ = try runner.output("gpg", ["--batch", "--yes", "--pinentry-mode", "loopback", "--passphrase", "fixture-only-passphrase",
                                      "--local-user", fingerprint, "--output", "/dev/null", "--sign"])
        let config = directory.appendingPathComponent("dotsecenv config").path
        let vault = directory.appendingPathComponent("encrypted vault").path
        let common = ["--no-pinentry", "--config", config]
        _ = try runner.output(binary, common + ["init", "config", "--vault", vault])
        _ = try runner.output(binary, common + ["init", "vault", "--vault", vault])
        _ = try runner.output(binary, common + ["login", fingerprint])
        let unregisteredVault = directory.appendingPathComponent("unregistered restart vault")
        _ = try runner.output(binary, common + ["init", "vault", "--vault", unregisteredVault.path])
        let emptyVault = try Data(contentsOf: unregisteredVault)
        XCTAssertThrowsError(try writeSecret("authrestart::UNREGISTERED", password: "synthetic password", home: directory,
            config: config, vault: unregisteredVault.path, gpgHome: gpgHome.path,
            process: SecretProcess(environment: environment, executable: binary))) { error in
            XCTAssertTrue(String(describing: error).contains("No password was stored"))
            XCTAssertTrue(String(describing: error).contains(unregisteredVault.path))
            XCTAssertTrue(String(describing: error).contains(config))
        }
        XCTAssertEqual(try Data(contentsOf: unregisteredVault), emptyVault)
        func store(_ key: String, _ value: String) throws {
            try writeSecret(key, password: value, home: directory, config: config, vault: vault, gpgHome: gpgHome.path,
                            process: SecretProcess(environment: environment, executable: binary))
        }
        try store("herdofmacs::TELEGRAM_TOKEN", "123:synthetic_TEST")
        try store("herdofmacs::TELEGRAM_CHAT_ID", "-1001234567890")
        let settings = try Settings.parse("""
        telegram:
          dotsecenv_config: '\(config)'
          gpg_home: '\(gpgHome.path)'
        """)
        let process = SecretProcess(environment: environment, executable: binary)
        for password in [" &<synthetic café>\t ", "synthetic\r", String(repeating: "a", count: 16 * 1024)] {
            try store("authrestart::MACMINI.LOCAL", password)
            XCTAssertEqual(try readSecret("authrestart::MACMINI.LOCAL", home: directory, config: config,
                                          vault: vault, gpgHome: gpgHome.path, process: process), password)
        }
        let credentials = try Credentials.load(paths, settings: settings, process: process)
        XCTAssertEqual(credentials.token, "123:synthetic_TEST")
        XCTAssertEqual(credentials.chatID, "-1001234567890")
        XCTAssertFalse(readText(URL(fileURLWithPath: vault)).contains("123:synthetic_TEST"))
        try store("herdofmacs::TELEGRAM_TOKEN", "456:rotated_TEST")
        XCTAssertEqual(try Credentials.load(paths, settings: settings, process: process).token, "456:rotated_TEST")
        var missing = settings; missing.telegram?.chat_id_secret = "herdofmacs::ABSENT"
        XCTAssertThrowsError(try Credentials.load(paths, settings: missing, process: process))
        let pinentry = gpgHome.appendingPathComponent("pinentry")
        let pinentryUsed = URL(fileURLWithPath: pinentry.path + ".used")
        try atomicWrite("""
        #!/bin/sh
        printf 'OK\\n'
        while IFS= read -r command; do
            case "$command" in
                GETPIN*) touch "$0.used"; printf 'D fixture-only-passphrase\\n' ;;
                BYE*) printf 'OK\\n'; exit 0 ;;
            esac
            printf 'OK\\n'
        done
        """, to: pinentry)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: pinentry.path)
        try atomicWrite("pinentry-program \(pinentry.path)\n", to: gpgHome.appendingPathComponent("gpg-agent.conf"))
        _ = try runner.output("gpgconf", ["--kill", "gpg-agent"])
        XCTAssertThrowsError(try Credentials.load(paths, settings: settings, process: process)) { error in
            XCTAssertTrue(String(describing: error).contains("herd unlock credentials"))
            XCTAssertFalse(String(describing: error).contains("rotated_TEST"))
        }
        XCTAssertEqual(Credentials.problem(paths, settings: settings, process: process), "GPG key is locked or missing · unlock: herd unlock credentials")
        XCTAssertFalse(FileManager.default.fileExists(atPath: pinentryUsed.path))
        try store("authrestart::MACMINI.LOCAL", "synthetic unlocked password")
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinentryUsed.path))
        XCTAssertEqual(try readSecret("authrestart::MACMINI.LOCAL", home: directory, config: config,
                                      vault: vault, gpgHome: gpgHome.path, process: process), "synthetic unlocked password")
        try FileManager.default.removeItem(at: pinentryUsed)
        _ = try runner.output("gpgconf", ["--kill", "gpg-agent"])
        XCTAssertNotNil(Credentials.problem(paths, settings: settings, process: process))
        try Credentials.unlock(paths, settings: settings, process: process)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pinentryUsed.path))
        XCTAssertNil(Credentials.problem(paths, settings: settings, process: process))
    }
}

final class ProcessRunnerSignalTests: XCTestCase {
    /// Children must not inherit ignored or blocked signals: codex (tokio)
    /// hung forever under the runner until they were reset.
    func testChildrenStartWithDefaultSignalHandling() throws {
        let previous = signal(SIGUSR1, SIG_IGN)
        var blocked = sigset_t(), old = sigset_t()
        sigemptyset(&blocked); sigaddset(&blocked, SIGUSR2)
        pthread_sigmask(SIG_BLOCK, &blocked, &old)
        defer { signal(SIGUSR1, previous); pthread_sigmask(SIG_SETMASK, &old, nil) }
        let runner = ProcessRunner()
        // With the parent's state inherited, each shell would survive its own signal.
        for name in ["USR1", "USR2"] {
            let result = try runner.run(Invocation(executable: "/bin/sh", arguments: ["-c", "kill -\(name) $$; echo survived"], timeout: 10))
            XCTAssertFalse(result.output.contains("survived"), name)
            XCTAssertNotEqual(result.status, 0, name)
        }
    }
}
