import XCTest
@testable import HerdOfMacsCore

let publicBlob = Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32] + Array(repeating: UInt8(0), count: 32)).base64EncodedString()

final class AuthRestartSetupTests: TemporaryTest {
    /// What the other machine answers, by a part of the command.
    var login = ProcessResult(status: 0, output: ""), system = "Darwin:true:", agent = "", names = ""
    var runner = RecordingRunner(), sent: [(arguments: [String], input: Data)] = [], questions: [String] = [], said: [String] = [], remembered: [String] = []
    var answers: [String: Int] = [:], password: String? = "synthetic account password"
    var restart: AuthRestart { get throws { AuthRestart(paths: paths, settings: try Settings.parse("{}")) } }
    var target: AuthRestart.Target? { get throws { try restart.targets().first } }
    var stored: [String] { readText(directory.appendingPathComponent("stored")).split(separator: "\n").map(String.init) }

    override func setUpWithError() throws {
        try super.setUpWithError()
        let binary = directory.appendingPathComponent(".local/bin/dotsecenv")
        try atomicWrite("""
        #!/bin/sh
        case "$*" in
            *' secret get') cat "$HOME/names" 2>/dev/null; exit 0 ;;
            *' secret get -- '*) echo 'synthetic account password'; exit 0 ;;
        esac
        [ "$(cat)" = 'synthetic account password' ] || exit 9
        for last; do :; done
        printf '%s\\n' "$last" >> "$HOME/stored"
        """, to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        runner.respond = { [unowned self] call in
            let command = call.arguments.last ?? ""
            switch call.executable {
            case "/usr/bin/ssh-keygen":
                let key = URL(fileURLWithPath: call.arguments[call.arguments.firstIndex(of: "-f")! + 1])
                try atomicWrite("synthetic private fixture", to: key)
                try atomicWrite("ssh-ed25519 \(publicBlob) fixture\n", to: URL(fileURLWithPath: key.path + ".pub"))
            case "ssh-add": return ProcessResult(status: agent.isEmpty ? 1 : 0, output: agent)
            case "ssh-keygen": return ProcessResult(status: command.hasSuffix("id_rsa") ? 255 : 0, output: "ssh-ed25519 QUJD from-private\n")
            case "ssh-copy-id": login = ProcessResult(status: 0, output: "")
            case "ssh" where call.arguments.contains("-G"):
                return ProcessResult(status: 0, output: command == "localhost" ? "identityfile ~/.ssh/id_rsa\nidentityfile ~/.ssh/id_ed25519\n" : "hostname \(command.components(separatedBy: "@").last!)\nport 22\n")
            case "ssh" where call.arguments.contains("StrictHostKeyChecking=ask"): login = ProcessResult(status: 255, output: "Permission denied (publickey).")
            case "ssh" where command == "true": return login
            case "ssh" where command.contains("isactive 2>"): return ProcessResult(status: 0, output: "motd\nherd:\(system)\n")
            default: break
            }
            return ProcessResult(status: 0, output: "")
        }
    }
    func setup() throws -> AuthRestartSetup {
        AuthRestartSetup(paths: paths, settings: try Settings.parse("{}"), runner: runner, readPassword: { [unowned self] _ in password },
                         send: { [unowned self] in sent.append(($0, $1)); _ = $2; return 0 }, ask: { _ in "admin@Mini.local" },
                         choose: { [unowned self] choices, _, question in
                             questions.append(question)
                             guard let answer = answers[question] ?? (question.hasPrefix("Let this") || question.hasPrefix("Make") ? 0 : nil) else { throw VitalsError("Cancelled") }
                             XCTAssertTrue(choices.indices.contains(answer), "\(choices)")
                             return answer
                         }, say: { [unowned self] in said.append($0) }, remember: { [unowned self] in remembered.append($0) })
    }
    var installs: [Invocation] { runner.calls.filter { $0.arguments.last?.contains("lockf") == true } }

    func testAStoredPasswordGoesToTheVaultAndToSudoOnly() throws {
        let text = try setup().run(destination: "admin@my-mac-mini.example.ts.net", options: .init(readsPassword: true))
        let reference = "authrestart::MY_MAC_MINI.EXAMPLE.TS.NET"
        XCTAssertEqual(stored, [reference])
        XCTAssertEqual(try target?.passwordSecret, reference); XCTAssertEqual(try target?.canReboot, true); XCTAssertEqual(try target?.reboot, .filevault)
        XCTAssertEqual(sent.count, 1); XCTAssertEqual(sent[0].input, Data("synthetic account password\n".utf8))
        XCTAssertTrue(sent[0].arguments.contains("BatchMode=yes")); XCTAssertTrue(sent[0].arguments.last!.contains(" stdin filevault"))
        XCTAssertFalse(sent[0].arguments.joined().contains("synthetic account"))
        XCTAssertTrue(text.contains("~/.config/herdofmacs/vault · \(reference)"), text)
        XCTAssertFalse(text.contains("synthetic account")); XCTAssertFalse(readText(try restart.hostsFile).contains("synthetic account"))
        XCTAssertEqual(remembered, ["admin@my-mac-mini.example.ts.net"])
        XCTAssertEqual(try restart.keyFile("my-mac-mini.example.ts.net").path, directory.path + "/.ssh/herdofmacs-reboot-my-mac-mini.example.ts.net")
        // A second run without a password uses the stored one and keeps the key.
        _ = try setup().run(destination: "admin@my-mac-mini.example.ts.net")
        XCTAssertEqual(sent.count, 2); XCTAssertEqual(sent[1].input, sent[0].input)
        system = "Darwin:true:free"
        _ = try setup().run(destination: "admin@my-mac-mini.example.ts.net")
        XCTAssertEqual(try target?.passwordSecret, reference)
        XCTAssertEqual(runner.calls.filter { $0.executable == "/usr/bin/ssh-keygen" }.count, 1)
        XCTAssertTrue(installs[0].arguments.last!.contains(" none filevault")); XCTAssertFalse(installs[0].interactive)
    }
    func testASecretFromTheVaultIsUsedAndNotStoredAgain() throws {
        _ = try setup().run(destination: "admin@mini.local", options: .init(reference: "my::PASSWORD"))
        XCTAssertEqual(try target?.passwordSecret, "my::PASSWORD"); XCTAssertEqual(stored, [])
        XCTAssertEqual(sent.first?.input, Data("synthetic account password\n".utf8))
    }
    func testAMacWithoutFileVaultStoresNoPassword() throws {
        system = "Darwin:false:"
        let text = try setup().run(destination: "admin@mini.local", options: .init(readsPassword: true))
        XCTAssertEqual(stored, []); XCTAssertNil(try target?.passwordSecret); XCTAssertEqual(try target?.reboot, .plain)
        XCTAssertTrue(sent[0].arguments.last!.contains(" stdin plain")); XCTAssertTrue(text.contains("  reboot    yes\n")); XCTAssertFalse(text.contains("password "))
    }
    func testALinuxMachineIsRebootedLikeAMacWithoutFileVault() throws {
        system = "Linux::free"
        XCTAssertTrue(try setup().run(destination: "admin@mini.local").contains("  reboot    yes\n")); XCTAssertEqual(try target?.reboot, .plain)
        _ = try setup().guide()
        XCTAssertTrue(said.joined().contains("If its disk is encrypted, it stops there")); XCTAssertFalse(questions.contains("Where should it come from?"))
    }
    func testWithoutQuestionsEachMissingPartIsAnErrorThatSaysWhatToDo() throws {
        func fails(_ expected: String, _ options: AuthRestartSetup.Options = .init()) {
            XCTAssertThrowsError(try setup().run(destination: "admin@mini.local", options: options)) { XCTAssertTrue("\($0)".contains(expected), "\($0)") }
            XCTAssertFalse(runner.calls.contains(where: \.interactive)); XCTAssertEqual(questions, [])
        }
        for (output, expected) in [("Host key verification failed.", "herd add machine --interactive"), ("admin@mini.local: Permission denied (publickey).", "accepts none of this machine's SSH keys"),
                                   ("WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!\nHost key verification failed.", "ssh-keygen -R mini.local"), ("ssh: connect to host mini.local port 22: Operation timed out", "does not answer: ssh: connect")] {
            login = ProcessResult(status: 255, output: output); fails(expected)
            XCTAssertNil(try target)
        }
        login = ProcessResult(status: 0, output: "")
        fails("sudo there needs a password")
        XCTAssertEqual(try target?.canReboot, false, "the login that works stays saved")
        system = "FreeBSD::free"; fails("runs FreeBSD")
        system = "Darwin:true:"; password = nil; fails("No password was given", .init(readsPassword: true))
        XCTAssertEqual(sent.count, 0); XCTAssertEqual(installs.count, 0)
    }
    func testDisallowRebootingOnlySavesTheLogin() throws {
        let text = try setup().run(destination: "admin@mini.local", options: .init(allowsRebooting: false))
        XCTAssertEqual(runner.calls.count, 1); XCTAssertEqual(try target?.canReboot, false); XCTAssertEqual(remembered, ["admin@mini.local"])
        XCTAssertTrue(text.contains("  reboot    no")); XCTAssertFalse(text.contains("herd reboot machine"))
        XCTAssertThrowsError(try restart.run(host: "mini.local")) { XCTAssertTrue("\($0)".contains("added without rebooting")) }
    }
    func testAnSSHAliasCannotBeRebooted() throws {
        let respond = runner.respond
        runner.respond = { $0.arguments.contains("-G") ? ProcessResult(status: 0, output: "hostname mini.tail.ts.net\nport 22\n") : try respond($0) }
        XCTAssertThrowsError(try setup().run(destination: "admin@mini")) { XCTAssertTrue("\($0)".contains("admin@mini.tail.ts.net"), "\($0)") }
        XCTAssertEqual(installs.count, 0)
    }
    func testTheKeyOfAnEarlierVersionMovesToTheSSHFolder() throws {
        let old = paths.config.appendingPathComponent("authrestart-keys/mini.local/id_ed25519")
        try atomicWrite("old private", to: old); try atomicWrite("ssh-ed25519 \(publicBlob) old\n", to: URL(fileURLWithPath: old.path + ".pub"))
        try restart.remember(.init(host: "mini.local", user: "admin", passwordSecret: "a::B"))
        XCTAssertEqual(try restart.keyFile("mini.local").path, old.path); XCTAssertEqual(try target?.canReboot, true)
        system = "Darwin:true:free"
        _ = try setup().run(destination: "admin@mini.local")
        XCTAssertEqual(readText(try restart.keyFile("mini.local")), "old private"); XCTAssertEqual(try restart.keyFile("mini.local").path, directory.path + "/.ssh/herdofmacs-reboot-mini.local")
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path)); XCTAssertEqual(try target?.passwordSecret, "a::B")
    }
    func testAFailedInstallationKeepsOnlyTheLogin() throws {
        system = "Darwin:true:free"
        let respond = runner.respond
        runner.respond = { $0.arguments.last!.contains("lockf") ? ProcessResult(status: 1, output: "broken rule") : try respond($0) }
        XCTAssertThrowsError(try setup().run(destination: "admin@mini.local")) { XCTAssertTrue("\($0)".contains("broken rule")) }
        XCTAssertEqual(try target?.canReboot, false)
    }

    func testTheGuideTrustsInstallsAKeyAndStoresThePassword() throws {
        login = ProcessResult(status: 255, output: "Host key verification failed.")
        agent = "ssh-ed25519 \(publicBlob) laptop\nssh-rsa QUJDRA== work key\n"
        try atomicWrite("private", to: directory.appendingPathComponent(".ssh/id_rsa")); try atomicWrite("ssh-rsa QUJDREU= locked", to: directory.appendingPathComponent(".ssh/id_rsa.pub"))
        try atomicWrite("private", to: directory.appendingPathComponent(".ssh/id_ed25519"))
        answers = ["Which key?": 1, "Where should it come from?": 0]
        let text = try setup().guide()
        XCTAssertEqual(questions, ["Which key?", "Let this machine reboot mini.local?", "Where should it come from?", "Make these changes?"])
        let copy = try XCTUnwrap(runner.calls.first { $0.executable == "ssh-copy-id" })
        XCTAssertTrue(copy.interactive); XCTAssertEqual(copy.arguments.last, "admin@mini.local")
        XCTAssertEqual(try target?.installedKey, "ssh-rsa QUJDRA=="); XCTAssertEqual(try target?.passwordSecret, "authrestart::MINI.LOCAL"); XCTAssertEqual(stored, ["authrestart::MINI.LOCAL"])
        XCTAssertTrue(said.joined().contains("~/.ssh/id_rsa has a passphrase. To use it, run: ssh-add ~/.ssh/id_rsa"))
        XCTAssertTrue(said.joined().contains("encrypted with your GPG key: ~/.config/herdofmacs/vault, authrestart::MINI.LOCAL"))
        XCTAssertTrue(text.contains("herd reboot machine mini.local"))
    }
    func testTheGuideChangesNothingWhenItIsCancelled() throws {
        login = ProcessResult(status: 255, output: "Permission denied (publickey).")
        XCTAssertThrowsError(try setup().guide()) { XCTAssertTrue("\($0)".contains("Create one: ssh-keygen -t ed25519")) }
        agent = "ssh-ed25519 \(publicBlob) laptop\n"
        XCTAssertThrowsError(try setup().guide())
        XCTAssertFalse(runner.calls.contains { $0.executable == "ssh-copy-id" }); XCTAssertNil(try target)
        login = ProcessResult(status: 0, output: "")
        for (question, answer) in [("Let this machine reboot mini.local?", 1), ("Make these changes?", 1)] {
            answers = ["Where should it come from?": 1, question: answer]
            XCTAssertTrue(try setup().guide().contains("  reboot    no")); XCTAssertEqual(try target?.canReboot, false)
        }
        XCTAssertEqual(installs.count, 0); XCTAssertEqual(stored, [])
    }
    func testTheGuideOffersAStoredPasswordAndLetsSudoAsk() throws {
        try atomicWrite("authrestart::MINI.LOCAL\n", to: directory.appendingPathComponent("names"))
        answers = ["Where should it come from?": 0]
        _ = try setup().guide()
        XCTAssertEqual(try target?.passwordSecret, "authrestart::MINI.LOCAL"); XCTAssertEqual(stored, [])
        XCTAssertTrue(installs[0].interactive); XCTAssertTrue(installs[0].arguments.contains("-t")); XCTAssertTrue(installs[0].arguments.last!.contains(" terminal filevault"))
        answers = ["Where should it come from?": 2]
        _ = try setup().guide()
        XCTAssertNil(try target?.passwordSecret)
    }
    func testARebootKeyIsNeverOfferedAsALogin() throws {
        system = "Darwin:true:free"; _ = try setup().run(destination: "admin@mini.local")
        login = ProcessResult(status: 255, output: "Permission denied (publickey)."); agent = "ssh-ed25519 \(publicBlob) herdofmacs-authrestart\n"
        XCTAssertThrowsError(try setup().guide()) { XCTAssertTrue("\($0)".contains("No SSH key")) }
    }

    func testEachHostGetsOneVaultName() throws {
        for (host, name) in [("my-mac-mini.other.test", "MY_MAC_MINI.OTHER.TEST"), ("macmini.local.", "MACMINI.LOCAL"), ("a", "A"), ("192.0.2.1", "IP_192_0_2_1"), ("2001:db8::1", "IP_2001_DB8__1")] {
            XCTAssertEqual(try AuthRestartSetup.reference(for: host), "authrestart::" + name)
        }
        for host in ["a---b.local", "a..b.local", "a-", String(repeating: "a", count: 250)] {
            XCTAssertThrowsError(try AuthRestartSetup.reference(for: host)) { XCTAssertTrue("\($0)".contains("--filevault-password-ref")) }
        }
    }
    func testCLIDryRunAndRefusalsChangeNothing() throws {
        let process = ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path])
        try FileManager.default.removeItem(at: directory.appendingPathComponent(".local"))
        func herd(_ line: String, _ runner: ProcessRunner? = nil) throws -> ProcessResult {
            try (runner ?? process).run(Invocation(executable: repository.appendingPathComponent(".build/debug/herd").path, arguments: ["add", "machine"] + line.split(separator: " ").map(String.init)))
        }
        let dry = try herd("admin@mini.local --filevault-password --dry-run")
        XCTAssertEqual(dry.status, 0, dry.output); XCTAssertTrue(dry.output.contains("authrestart::MINI.LOCAL")); XCTAssertTrue(dry.output.contains("no connection was opened"))
        XCTAssertTrue(try herd("").output.contains("It sets up:"))
        for (line, expected) in [("--dry-run", "Missing user@host"), ("--interactive a@b", "takes no other argument"), ("a@b --filevault-password --filevault-password-ref x", "not both"),
                                 ("a@b --disallow-rebooting --filevault-password", "leaves out"), ("mini --dry-run", "user@host"), ("a@b --rebootable", "Unknown option")] {
            let result = try herd(line); XCTAssertEqual(result.status, 1, line); XCTAssertTrue(result.output.contains(expected), result.output)
        }
        let inCI = try herd("--interactive", ProcessRunner(environment: ["HOME": directory.path, "HERDOFMACS_DIR": repository.path, "CI": "1"]))
        XCTAssertEqual(inCI.status, 1); XCTAssertTrue(inCI.output.contains("CI is set"), inCI.output)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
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
        // Share the executables. Each simulated Mac keeps its inputs and logs in its own HOME.
        let tools = repository.appendingPathComponent("Tests/Fixtures/reboot")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("tools"), withDestinationURL: tools)
        let bin = directory.appendingPathComponent(".local/bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("dotsecenv"),
                                                   withDestinationURL: tools.appendingPathComponent("dotsecenv"))
    }

    func deploy(shell: String = "/bin/sh", blob: String = publicBlob, password: String? = nil, plain: Bool = false) throws -> ProcessResult {
        let settings = try Settings.parse("{}")
        let restart = AuthRestart(paths: paths, settings: settings)
        let key = restart.keyFile("macmini.local")
        try atomicWrite("synthetic private fixture", to: key)
        try atomicWrite("ssh-ed25519 \(blob) fixture\n", to: URL(fileURLWithPath: key.path + ".pub"))
        try? FileManager.default.removeItem(at: restart.hostsFile)
        let runner = RecordingRunner()
        var result: ProcessResult?
        func remoteCommand(_ arguments: [String]) throws -> String {
            var command = try XCTUnwrap(arguments.last)
            for name in ["uname", "id", "fdesetup"] {
                command = command.replacingOccurrences(of: "$(/usr/bin/" + name, with: #"$("$HOME/../tools/\#(name)""#)
            }
            command = command.replacingOccurrences(of: "/usr/bin/sudo ", with: #""$HOME/../tools/sudo" "#)
            #if !os(macOS)
            command = command.replacingOccurrences(of: "/usr/bin/lockf", with: #""$HOME/../tools/lockf""#)
            #endif
            return command
        }
        runner.respond = { invocation in
            guard invocation.arguments.last!.contains("lockf") else {
                return ProcessResult(status: 0, output: invocation.arguments.last!.contains("isactive 2>") ? "herd:Darwin:\(!plain):" : "")
            }
            let command = try remoteCommand(invocation.arguments)
            result = try ProcessRunner(environment: ["HOME": self.remoteHome.path]).run(
                Invocation(executable: shell, arguments: ["-c", command]))
            return try XCTUnwrap(result)
        }
        do {
            _ = try AuthRestartSetup(paths: paths, settings: settings, runner: runner, readPassword: { _ in password },
                send: { arguments, input, _ in
                    guard let command = try? remoteCommand(arguments) else { XCTFail("Missing remote command"); return 1 }
                    let status = SecretInputProcess(environment: ["HOME": self.remoteHome.path], executable: shell)
                        .send(arguments: ["-c", command], input: input, home: self.remoteHome)
                    result = ProcessResult(status: status, output: "")
                    return status
                }, ask: { _ in "admin@macmini.local" },
                choose: { choices, _, question in question.hasPrefix("Where") && password == nil ? choices.count - 1 : 0 }, say: { _ in }).guide()
        } catch {
            if result == nil { throw error }
        }
        let output = try XCTUnwrap(result)
        XCTAssertEqual(try restart.targets().first?.canReboot, output.succeeded)
        return output
    }

    func testALinuxMachineGetsTheSameRuleWithItsOwnInstall() throws {
        try atomicWrite("", to: remoteHome.appendingPathComponent("linux"))
        let result = try deploy(plain: true); XCTAssertEqual(result.status, 0, result.output)
        XCTAssertEqual(readText(remoteHome.appendingPathComponent("installed-rule")), "admin ALL=(root) NOPASSWD: /sbin/shutdown -r now\n")
        XCTAssertTrue(readText(sudoLog).contains("install -g root -m 0440"))
    }
    func testAPlainRebootRunsOnlyForItsOwnWordAndReplacesTheOtherKind() throws {
        try atomicWrite(normalKey, to: authorized)
        XCTAssertTrue(try deploy().succeeded)
        for _ in 0..<2 { let result = try deploy(plain: true); XCTAssertEqual(result.status, 0, result.output) }
        let lines = readText(authorized).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3); XCTAssertTrue(readText(authorized).hasPrefix(normalKey))
        XCTAssertEqual(readText(remoteHome.appendingPathComponent("installed-rule")), "admin ALL=(root) NOPASSWD: /sbin/shutdown -r now\n")
        let command = try XCTUnwrap(lines[2].components(separatedBy: "\"").dropFirst().first).replacingOccurrences(of: "sudo", with: "echo ran")
        XCTAssertTrue(command.contains("$SSH_ORIGINAL_COMMAND"), command)
        for (word, expected) in [("herd-reboot", "ran -n /sbin/shutdown -r now\n"), ("true", ""), ("", ""), ("herd-reboot; id", "")] {
            let run = try ProcessRunner(environment: ["SSH_ORIGINAL_COMMAND": word]).run(Invocation(executable: "/bin/sh", arguments: ["-c", command]))
            XCTAssertEqual(run.output, expected, word)
        }
        XCTAssertTrue(try deploy().succeeded)
        XCTAssertTrue(readText(authorized).hasSuffix("authrestart -inputplist\" ssh-ed25519 \(publicBlob) herdofmacs-authrestart\n")); XCTAssertEqual(readText(authorized).split(separator: "\n").count, 3)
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
        try atomicWrite("", to: remoteHome.appendingPathComponent("probe-error"))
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
            try atomicWrite(failure, to: remoteHome.appendingPathComponent("fail-sudo"))
            let result = try deploy()
            XCTAssertNotEqual(result.status, 0)
            XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: authorized.deletingLastPathComponent().path).contains { $0.hasPrefix(".herdofmacs-") })
        }
    }

    func testUnsupportedTargetsDoNotAuthorizeTheKey() throws {
        for check in ["isactive", "supportsauthrestart"] {
            let unsupported = remoteHome.appendingPathComponent(check)
            try atomicWrite("", to: unsupported)
            XCTAssertNotEqual(try deploy().status, 0)
            try FileManager.default.removeItem(at: unsupported)
            XCTAssertFalse(FileManager.default.fileExists(atPath: authorized.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: sudoLog.path))
        }
    }

    func testInvalidRemoteUserDoesNotWriteSudoers() throws {
        for user in ["root", "admin ALL", "1admin"] {
            try atomicWrite(user, to: remoteHome.appendingPathComponent("user"))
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
