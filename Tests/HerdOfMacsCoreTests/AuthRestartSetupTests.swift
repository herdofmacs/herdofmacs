import XCTest
@testable import HerdOfMacsCore

private let publicBlob = Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32] + Array(repeating: UInt8(0), count: 32)).base64EncodedString()

final class AuthRestartSetupTests: TemporaryTest {
    func testSetupStoresPipedPasswordAtTheDefaultHostReference() throws {
        let host = "my-mac-mini.example.ts.net"
        let reference = "authrestart::MY_MAC_MINI.EXAMPLE.TS.NET"
        let restart = AuthRestart(paths: paths, settings: try Settings.parse("{}"))
        let key = restart.keyFile(host)
        try atomicWrite("synthetic private fixture", to: key)
        try atomicWrite("ssh-ed25519 \(publicBlob) fixture\n", to: URL(fileURLWithPath: key.path + ".pub"))
        let binary = directory.appendingPathComponent(".local/bin/dotsecenv")
        try atomicWrite("""
        #!/bin/sh
        case "$*" in *' secret get') exit 0 ;; esac
        [ "$(cat)" = 'synthetic account password' ] || exit 9
        printf '%s\\n' "$@" > "$HOME/store-arguments"
        """, to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        let input = Pipe(), savedInput = dup(STDIN_FILENO)
        try input.fileHandleForWriting.write(contentsOf: Data("synthetic account password\n".utf8))
        try input.fileHandleForWriting.close()
        XCTAssertNotEqual(savedInput, -1)
        defer { dup2(savedInput, STDIN_FILENO); close(savedInput) }
        XCTAssertNotEqual(dup2(input.fileHandleForReading.fileDescriptor, STDIN_FILENO), -1)
        var sends = 0
        let send: ([String], Data, URL) -> Int32 = { arguments, input, _ in
            sends += 1
            XCTAssertEqual(input, Data("synthetic account password\n".utf8))
            XCTAssertTrue(arguments.contains("BatchMode=yes"))
            XCTAssertTrue(arguments.contains("-T"))
            XCTAssertFalse(arguments.joined().contains("synthetic account password"))
            return 0
        }
        let trustRunner = RecordingRunner()
        let setup = AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: trustRunner, send: send)
        let message = try setup.run(destination: "admin@" + host)
        let trust = try XCTUnwrap(trustRunner.calls.first)
        XCTAssertTrue(trust.interactive)
        XCTAssertTrue(trust.arguments.contains("StrictHostKeyChecking=ask"))
        XCTAssertEqual(Array(trust.arguments.suffix(2)), ["admin@" + host, "true"])
        let storedBefore = readText(directory.appendingPathComponent("store-arguments"))
        let untrusted = RecordingRunner()
        untrusted.respond = { _ in ProcessResult(status: 255, output: "") }
        XCTAssertThrowsError(try AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: untrusted,
                                                  readPassword: { "synthetic account password" }, send: send)
            .run(destination: "admin@" + host, passwordSecret: "untrusted::ACCOUNT")) { error in
            XCTAssertTrue(String(describing: error).contains("nothing was stored"))
        }
        XCTAssertEqual(readText(directory.appendingPathComponent("store-arguments")), storedBefore)
        XCTAssertEqual(sends, 1)
        XCTAssertEqual(try restart.targets().first?.passwordSecret, reference)
        XCTAssertTrue(message.contains(reference))
        XCTAssertTrue(message.contains("\n  Host:    \(host)\n"))
        XCTAssertTrue(message.contains("\n  Secret:  \(reference)\n"))
        XCTAssertTrue(message.hasSuffix("\n  herd reboot machine \(host)\n"))
        XCTAssertEqual(readText(directory.appendingPathComponent("store-arguments")).split(separator: "\n").map(String.init),
                       ["--config", directory.path + "/.config/dotsecenv/config", "--vault",
                        paths.config.appendingPathComponent("vault").path, "secret", "store", "--", reference])
        XCTAssertFalse(message.contains("synthetic account password"))
        XCTAssertFalse(readText(restart.hostsFile).contains("synthetic account password"))
        let explicit = AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner(),
                                        readPassword: { "synthetic account password" }, send: send)
        _ = try explicit.run(destination: "admin@" + host, passwordSecret: "other::ACCOUNT")
        XCTAssertEqual(try restart.targets().first?.passwordSecret, "other::ACCOUNT")
        XCTAssertTrue(readText(directory.appendingPathComponent("store-arguments")).hasSuffix("other::ACCOUNT\n"))

        let before = readText(restart.hostsFile)
        try atomicWrite("#!/bin/sh\ncat >/dev/null\nexit 4\n", to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        XCTAssertThrowsError(try explicit.run(destination: "admin@" + host)) { error in
            XCTAssertTrue(String(describing: error).contains("GPG operation failed"))
        }
        XCTAssertEqual(readText(restart.hostsFile), before)
        XCTAssertEqual(sends, 2)
    }

    func testSetupWithoutSecretReusesThePairAndPreservesSavedReference() throws {
        let runner = RecordingRunner()
        runner.respond = { invocation in
            if invocation.executable == "/usr/bin/ssh-keygen" {
                let index = try XCTUnwrap(invocation.arguments.firstIndex(of: "-f"))
                let key = URL(fileURLWithPath: invocation.arguments[index + 1])
                try atomicWrite("synthetic private fixture", to: key)
                try atomicWrite("ssh-ed25519 \(publicBlob) fixture\n", to: URL(fileURLWithPath: key.path + ".pub"))
            }
            return ProcessResult(status: 0, output: "")
        }
        let settings = try Settings.parse("{}")
        let setup = AuthRestartSetup(paths: paths, settings: settings, runner: runner, readPassword: { nil })
        XCTAssertTrue(try setup.run(destination: "admin@macmini.local").contains("configured"))
        XCTAssertNil(try AuthRestart(paths: paths, settings: settings).targets().first?.passwordSecret)
        _ = try setup.run(destination: "admin@macmini.local", passwordSecret: "mini::PASSWORD")
        _ = try setup.run(destination: "admin@macmini.local")
        XCTAssertEqual(runner.calls.filter { $0.executable == "/usr/bin/ssh-keygen" }.count, 1)
        let deployments = runner.calls.filter { $0.executable == "/usr/bin/ssh" }
        XCTAssertEqual(deployments.count, 3)
        XCTAssertTrue(deployments.allSatisfy(\.interactive))
        let deployment = try XCTUnwrap(deployments.first)
        XCTAssertEqual(deployment.arguments.dropLast().suffix(2), ["--", "admin@macmini.local"])
        XCTAssertTrue(deployment.arguments.contains("IdentitiesOnly=yes"))
        XCTAssertFalse(deployment.arguments.joined().contains("synthetic private"))
        let restart = AuthRestart(paths: paths, settings: settings)
        let target = try XCTUnwrap(restart.targets().first)
        XCTAssertEqual(target.host, "macmini.local")
        XCTAssertEqual(target.user, "admin")
        XCTAssertEqual(target.passwordSecret, "mini::PASSWORD")
        XCTAssertNil(target.lastRestart)
        _ = try setup.run(destination: "other@macmini.local")
        XCTAssertNil(try restart.targets().first?.passwordSecret)
        _ = try setup.run(destination: "admin@macmini.local", useHostSecret: true)
        XCTAssertEqual(try restart.targets().first?.passwordSecret, "authrestart::MACMINI.LOCAL")
        _ = try setup.run(destination: "admin@macmini.local")
        XCTAssertEqual(try restart.targets().first?.passwordSecret, "authrestart::MACMINI.LOCAL")
    }

    func testCLISetupWithoutPasswordReferenceCanDryRun() throws {
        let runner = ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path])
        let result = try runner.run(Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path,
            arguments: ["add", "machine", "admin@macmini.local", "--rebootable", "--dry-run"]))
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(result.output.contains("[dry-run]"))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testCLISetupDerivesTheHostReferenceWithoutCreatingState() throws {
        let runner = ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path])
        for (host, key) in [("My-Mac-Mini.example.ts.net", "MY_MAC_MINI.EXAMPLE.TS.NET"),
                            ("my-mac-mini.other.test", "MY_MAC_MINI.OTHER.TEST"),
                            ("macmini.local.", "MACMINI.LOCAL"), ("a", "A")] {
            let result = try runner.run(Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path,
                arguments: ["add", "machine", "admin@" + host, "--rebootable", "--password-secret", "--dry-run"]))
            XCTAssertEqual(result.status, 0, result.output)
            XCTAssertTrue(result.output.contains("authrestart::" + key), result.output)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testHostsWithoutAValidDefaultNameAcceptAnExplicitReference() throws {
        let runner = RecordingRunner()
        let setup = AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: runner, readPassword: { nil })
        for host in ["192.0.2.1", "2001:db8::1", "a---b.local", "a..b.local", "a-", String(repeating: "a", count: 250)] {
            XCTAssertThrowsError(try setup.run(destination: "admin@" + host, useHostSecret: true, dryRun: true)) { error in
                XCTAssertTrue(String(describing: error).contains("Pass --password-secret reference"))
            }
            XCTAssertTrue(try setup.run(destination: "admin@" + host, passwordSecret: "mini::PASSWORD", dryRun: true).contains("mini::PASSWORD"))
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testSetupDryRunHasNoSideEffects() throws {
        let runner = RecordingRunner()
        let setup = AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: runner,
                                    readPassword: { XCTFail("Dry run read password input"); return nil })
        XCTAssertTrue(try setup.run(destination: "admin@macmini.local", passwordSecret: "mini::PASSWORD", dryRun: true).contains("dry-run"))
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testFailedDeploymentDoesNotRegisterHostOrOverwriteKey() throws {
        let settings = try Settings.parse("{}")
        let restart = AuthRestart(paths: paths, settings: settings)
        let key = restart.keyFile("macmini.local")
        try atomicWrite("existing private fixture", to: key)
        try atomicWrite("ssh-ed25519 \(publicBlob)\n", to: URL(fileURLWithPath: key.path + ".pub"))
        let runner = RecordingRunner(); runner.respond = { _ in ProcessResult(status: 1, output: "failed") }
        XCTAssertThrowsError(try AuthRestartSetup(paths: paths, settings: settings, runner: runner, readPassword: { nil }).run(destination: "admin@macmini.local", passwordSecret: "mini::PASSWORD"))
        XCTAssertEqual(readText(key), "existing private fixture")
        XCTAssertFalse(FileManager.default.fileExists(atPath: restart.hostsFile.path))
        XCTAssertEqual(runner.calls.count, 1)
    }
}

final class AuthRestartInstallerTests: TemporaryTest {
    var remoteHome: URL { directory.appendingPathComponent("remote home with ' quote") }
    var authorized: URL { remoteHome.appendingPathComponent(".ssh/authorized_keys") }
    var sudoLog: URL { remoteHome.appendingPathComponent("sudo.log") }
    let normalKey = "# normal shell key\nssh-ed25519 OTHERKEY normal\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createDirectory(at: remoteHome, withIntermediateDirectories: true)
        try stub("uname", "printf 'Darwin\\n'")
        try stub("id", "case $1 in -un) echo admin;; -u) echo 501;; *) exit 1;; esac")
        try stub("fdesetup", "case $1 in isactive|supportsauthrestart) echo true;; *) exit 1;; esac")
        try stub("sudo", #"""
        printf '%s\n' "$*" >> "$HOME/sudo.log"
        if [ "$1" = -S ]; then
          [ "$2" = -p ] && [ -z "$3" ] && [ "$4" = -v ] || exit 1
          if [ ! -e "$HOME/no-password-needed" ]; then
            IFS= read -r password
            [ "$password" = 'synthetic account password' ] || exit 1
          fi
          touch "$HOME/authenticated"
          exit 0
        fi
        if [ "$1" = -n ]; then
          [ -e "$HOME/authenticated" ] && [ -z "$(cat)" ] || exit 1
          shift
        fi
        case "$*" in
          '/usr/sbin/visudo -cf '*) /bin/cp "$3" "$HOME/checked-rule";;
          '/usr/bin/install -S -m 0440 -o root -g wheel '*) /bin/cp "$9" "$HOME/installed-rule";;
          '/usr/sbin/visudo -c'|'/bin/rm -f /etc/sudoers.d/macvitals-authrestart-501') ;;
          *) exit 1;;
        esac
        """#)
        #if !os(macOS)
        try stub("lockf", #"""
        [ "$1 $2 $3" = '-k -t 0' ] || exit 1
        shift 3
        lock=$1
        shift
        exec flock -n "$lock" "$@"
        """#)
        #endif
    }

    func stub(_ name: String, _ script: String) throws {
        let file = directory.appendingPathComponent(name)
        try atomicWrite("#!/bin/sh\nset -eu\n" + script + "\n", to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    func deploy(shell: String = "/bin/sh", blob: String = publicBlob, password: String? = nil) throws -> ProcessResult {
        let settings = try Settings.parse("{}")
        let restart = AuthRestart(paths: paths, settings: settings)
        let key = restart.keyFile("macmini.local")
        try atomicWrite("synthetic private fixture", to: key)
        try atomicWrite("ssh-ed25519 \(blob) fixture\n", to: URL(fileURLWithPath: key.path + ".pub"))
        let runner = RecordingRunner()
        var result: ProcessResult?
        func remoteCommand(_ arguments: [String]) throws -> String {
            var command = try XCTUnwrap(arguments.last)
            for name in ["uname", "id", "fdesetup"] {
                command = command.replacingOccurrences(of: "$(/usr/bin/" + name, with: "$(" + self.directory.appendingPathComponent(name).path)
            }
            command = command.replacingOccurrences(of: "/usr/bin/sudo ", with: self.directory.appendingPathComponent("sudo").path + " ")
            #if !os(macOS)
            command = command.replacingOccurrences(of: "/usr/bin/lockf", with: self.directory.appendingPathComponent("lockf").path)
            #endif
            return command
        }
        runner.respond = { invocation in
            XCTAssertEqual(invocation.executable, "/usr/bin/ssh")
            let command = try remoteCommand(invocation.arguments)
            result = try ProcessRunner(environment: ["HOME": self.remoteHome.path]).run(
                Invocation(executable: shell, arguments: ["-c", command]))
            return try XCTUnwrap(result)
        }
        let binary = directory.appendingPathComponent(".local/bin/dotsecenv")
        try atomicWrite("#!/bin/sh\ncat >/dev/null\n", to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        do {
            _ = try AuthRestartSetup(paths: paths, settings: settings, runner: runner, readPassword: { password },
                send: { arguments, input, _ in
                    guard let command = try? remoteCommand(arguments) else { XCTFail("Missing remote command"); return 1 }
                    let status = SecretInputProcess(environment: ["HOME": self.remoteHome.path], executable: shell)
                        .send(arguments: ["-c", command], input: input, home: self.remoteHome)
                    result = ProcessResult(status: status, output: "")
                    return status
                }).run(
                destination: "admin@macmini.local", passwordSecret: "mini::PASSWORD")
        } catch {
            if result == nil { throw error }
        }
        let output = try XCTUnwrap(result)
        XCTAssertEqual(FileManager.default.fileExists(atPath: restart.hostsFile.path), output.succeeded)
        return output
    }

    func testProvidedPasswordAuthenticatesSudoWithoutReachingCommandInput() throws {
        for alreadyAuthorized in [false, true] {
            if alreadyAuthorized { try atomicWrite("", to: remoteHome.appendingPathComponent("no-password-needed")) }
            XCTAssertTrue(try deploy(password: "synthetic account password").succeeded)
            XCTAssertTrue(readText(sudoLog).contains("-S -p  -v\n"))
            XCTAssertTrue(readText(sudoLog).contains("-n /usr/sbin/visudo -c\n"))
            XCTAssertFalse(readText(sudoLog).contains("synthetic account password"))
            XCTAssertTrue(readText(authorized).hasPrefix("restrict,"))
        }
    }

    func testFailedSudoPasswordCannotAuthorizeTheKey() throws {
        XCTAssertFalse(try deploy(password: "incorrect synthetic password").succeeded)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
    }

    func testStockToolsPreserveShellKeysAndReuseTheRestrictedKey() throws {
        try atomicWrite(normalKey, to: authorized)
        var shells = ["/bin/sh"]
        #if os(macOS)
        shells.append("/bin/zsh")
        #endif
        for shell in shells {
            for _ in 0..<2 {
                let result = try deploy(shell: shell)
                XCTAssertEqual(result.status, 0, result.output)
            }
        }
        XCTAssertEqual(readText(authorized), normalKey + "restrict,command=\"sudo -n /usr/bin/fdesetup authrestart -inputplist\" ssh-ed25519 \(publicBlob) herdofmacs-authrestart\n")
        XCTAssertEqual(readText(remoteHome.appendingPathComponent("installed-rule")), "admin ALL=(root) NOPASSWD: NOLOG_INPUT: NOLOG_OUTPUT: /usr/bin/fdesetup authrestart -inputplist\n")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: authorized.path)[.posixPermissions] as? Int, 0o600)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: authorized.deletingLastPathComponent().path)[.posixPermissions] as? Int, 0o700)
        XCTAssertTrue(readText(sudoLog).contains("/usr/sbin/visudo -c\n"))
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: authorized.deletingLastPathComponent().path).contains { $0.hasPrefix(".herdofmacs-") })
    }

    func testSetupReplacesTheMacvitalsKeyLineAndSudoersFile() throws {
        XCTAssertTrue(try deploy().succeeded)
        let current = readText(authorized)
        try atomicWrite(normalKey + current.replacingOccurrences(of: "herdofmacs-", with: "macvitals-"), to: authorized)
        let result = try deploy()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(readText(authorized), normalKey + current)
        XCTAssertTrue(readText(sudoLog).contains("/bin/rm -f /etc/sudoers.d/macvitals-authrestart-501\n"))
    }

    func testFreshTargetNeedsNoInstalledBinary() throws {
        let result = try deploy()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(readText(authorized).hasPrefix("restrict,command="))
        XCTAssertFalse(FileManager.default.fileExists(atPath: remoteHome.appendingPathComponent(".local/bin/herd").path))
    }

    func testFailedFileVaultProbeCannotAuthorizeTheKey() throws {
        try stub("fdesetup", "echo true; exit 1")
        XCTAssertNotEqual(try deploy().status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
    }

    func testReadOnlyAuthorizedKeysCanBeUpdated() throws {
        try atomicWrite(normalKey, to: authorized)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: authorized.path)
        let result = try deploy()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(readText(authorized).hasPrefix(normalKey + "restrict,command="))
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: authorized.path)[.posixPermissions] as? Int, 0o600)
    }

    func testMissingFinalNewlineDoesNotJoinKeys() throws {
        try atomicWrite("ssh-ed25519 OTHERKEY normal", to: authorized)
        let result = try deploy()
        XCTAssertEqual(result.status, 0, result.output)
        XCTAssertTrue(readText(authorized).hasPrefix("ssh-ed25519 OTHERKEY normal\nrestrict,"))
    }

    func testUnrestrictedDuplicateIsRejectedWithoutReplacingShellAccess() throws {
        let original = "ssh-ed25519 \(publicBlob) normal\n"
        try atomicWrite(original, to: authorized)
        XCTAssertNotEqual(try deploy().status, 0)
        XCTAssertEqual(readText(authorized), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
    }

    func testMalformedKeyIsRejectedBeforeSSH() throws {
        for blob in ["bad;id", "AAAA", publicBlob + ";command=bad"] {
            XCTAssertThrowsError(try deploy(blob: blob))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: remoteHome.path), [])
    }

    func testSudoFailuresDoNotAuthorizeTheKey() throws {
        for failure in ["-cf", "/usr/bin/install", "-c"] {
            try stub("sudo", "case \" $* \" in *' \(failure) '*) exit 1;; esac")
            let result = try deploy()
            XCTAssertNotEqual(result.status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: authorized.deletingLastPathComponent().path).contains { $0.hasPrefix(".herdofmacs-") })
        }
    }

    func testUnsupportedTargetsDoNotAuthorizeTheKey() throws {
        for check in ["isactive", "supportsauthrestart"] {
            try stub("fdesetup", "if [ \"$1\" = \(check) ]; then echo false; else echo true; fi")
            XCTAssertNotEqual(try deploy().status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
        }
    }

    func testInvalidRemoteUserDoesNotWriteSudoers() throws {
        for user in ["root", "admin ALL", "1admin"] {
            try stub("id", "case $1 in -un) echo '\(user)';; -u) echo 501;; esac")
            XCTAssertNotEqual(try deploy().status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
        }
    }

    func testSymlinkedAuthorizedKeysArePreserved() throws {
        let original = remoteHome.appendingPathComponent("managed-keys")
        try atomicWrite(normalKey, to: original)
        try FileManager.default.createDirectory(at: authorized.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: authorized, withDestinationURL: original)
        XCTAssertNotEqual(try deploy().status, 0)
        XCTAssertEqual(readText(original), normalKey)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
    }

    func testSymlinkedSSHDirectoryIsPreserved() throws {
        let original = remoteHome.appendingPathComponent("managed-ssh")
        try FileManager.default.createDirectory(at: original, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: authorized.deletingLastPathComponent(), withDestinationURL: original)
        XCTAssertNotEqual(try deploy().status, 0)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: original.path), [])
    }

    func testTargetLockExcludesAnotherInstaller() throws {
        let lock = try JobLock(authorized.deletingLastPathComponent().appendingPathComponent("herdofmacs-authrestart.lock"))
        XCTAssertNotEqual(try deploy().status, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
        withExtendedLifetime(lock) {}
    }
}

final class InteractiveProcessTests: XCTestCase {
    func testInteractiveChildUsesTheTerminalWhenStdinIsPiped() throws {
        let terminal = open("/dev/tty", O_RDONLY)
        guard terminal >= 0 else { throw XCTSkip("Run this test in a terminal to verify piped setup prompts") }
        close(terminal)
        let input = Pipe(), savedInput = dup(STDIN_FILENO)
        XCTAssertGreaterThanOrEqual(savedInput, 0)
        guard savedInput >= 0 else { return }
        defer { dup2(savedInput, STDIN_FILENO); close(savedInput) }
        try input.fileHandleForWriting.close()
        XCTAssertGreaterThanOrEqual(dup2(input.fileHandleForReading.fileDescriptor, STDIN_FILENO), 0)
        let result = try ProcessRunner().run(Invocation(executable: "/bin/sh", arguments: ["-c", "test -t 0"], interactive: true))
        XCTAssertEqual(result.status, 0)
    }

    func testInteractiveProcessesDisplayPromptsInsteadOfCapturingThem() throws {
        let pipe = Pipe()
        let previous = dup(STDOUT_FILENO)
        XCTAssertGreaterThanOrEqual(previous, 0)
        guard previous >= 0 else { return }
        defer { dup2(previous, STDOUT_FILENO); close(previous) }
        fflush(stdout)
        XCTAssertGreaterThanOrEqual(dup2(pipe.fileHandleForWriting.fileDescriptor, STDOUT_FILENO), 0)
        let result = try ProcessRunner().run(Invocation(executable: "/bin/sh", arguments: ["-c", "printf 'setup prompt'"], interactive: true))
        dup2(previous, STDOUT_FILENO)
        try pipe.fileHandleForWriting.close()
        XCTAssertEqual(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self), "setup prompt")
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "")
    }
}
