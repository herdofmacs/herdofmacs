import XCTest
@testable import HerdOfMacsCore

private let rebootBlob = publicBlob, loginBlob = "QUJDRA=="

final class MachineRemovalTests: TemporaryTest {
    var runner = RecordingRunner(), login = ProcessResult(status: 0, output: ""), questions: [String] = [], said = "", answers: [Int] = [], forgotten: [String] = []
    var target: URL { directory.appendingPathComponent("target") }
    var authorized: URL { target.appendingPathComponent(".ssh/authorized_keys") }
    var rule: URL { target.appendingPathComponent("sudoers.d/herdofmacs-authrestart-501") }
    var restart: AuthRestart { get throws { AuthRestart(paths: paths, settings: try Settings.parse("{}")) } }
    let rebootLine = "restrict,command=\"sudo -n /usr/bin/fdesetup authrestart -inputplist\" ssh-ed25519 \(publicBlob) herdofmacs-authrestart\n"

    override func setUpWithError() throws {
        try super.setUpWithError()
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("tools"), withDestinationURL: repository.appendingPathComponent("Tests/Fixtures/reboot"))
        let binary = directory.appendingPathComponent(".local/bin/dotsecenv")
        try atomicWrite("#!/bin/sh\n[ ! -f \"$HOME/locked\" ] || exit 1\ncase \"$*\" in *' get -- '*) echo 'synthetic account password' ;; *) echo \"$*\" >> \"$HOME/vault.log\" ;; esac\n", to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
        try atomicWrite("ssh-rsa OTHER mine\nssh-rsa \(loginBlob) laptop\n\(rebootLine)", to: authorized)
        try atomicWrite("rule", to: rule)
        try atomicWrite("private", to: restart.keyFile("mini.local")); try atomicWrite("ssh-ed25519 \(rebootBlob) x\n", to: URL(fileURLWithPath: restart.keyFile("mini.local").path + ".pub"))
        try restart.remember(.init(host: "mini.local", user: "admin", passwordSecret: "authrestart::MINI.LOCAL", installedKey: "ssh-rsa \(loginBlob)"))
        runner.respond = { [unowned self] call in
            if call.arguments.last == "true" { return login }
            return try ProcessRunner(environment: ["HOME": target.path]).run(Invocation(executable: "/bin/sh", arguments: ["-c", onTarget(call.arguments)]))
        }
    }
    func onTarget(_ arguments: [String]) -> String {
        var command = arguments.last!.replacingOccurrences(of: "$(/usr/bin/id", with: #"$("$HOME/../tools/id""#)
            .replacingOccurrences(of: "/usr/bin/sudo ", with: #""$HOME/../tools/sudo" "#).replacingOccurrences(of: "\"/etc/sudoers.d", with: "\"$HOME/sudoers.d")
        #if !os(macOS)
        command = command.replacingOccurrences(of: "/usr/bin/lockf", with: #""$HOME/../tools/lockf""#)
        #endif
        return command
    }
    func remove(_ host: String? = "mini.local", force: Bool = false, canAsk: Bool = false, others: [String] = []) throws -> String {
        try MachineRemoval(paths: paths, settings: try Settings.parse("{}"), runner: runner,
            send: { [unowned self] arguments, input, _ in
                XCTAssertFalse(arguments.joined().contains("synthetic account"))
                return SecretInputProcess(environment: ["HOME": target.path], executable: "/bin/sh").send(arguments: ["-c", onTarget(arguments)], input: input, home: target)
            }, choose: { [unowned self] _, _, question in
                questions.append(question)
                guard !answers.isEmpty else { throw VitalsError("Cancelled") }
                return answers.removeFirst()
            }, say: { [unowned self] in said += $0 + "\n" }, canAsk: canAsk, answered: others, forget: { [unowned self] in forgotten.append($0) }).run(host: host, force: force)
    }
    var vaultLog: String { readText(directory.appendingPathComponent("vault.log")) }
    func assertUntouched(file: StaticString = #filePath, line: UInt = #line) throws {
        XCTAssertTrue(readText(authorized).contains(rebootBlob), file: file, line: line); XCTAssertEqual(readText(rule), "rule", file: file, line: line)
        XCTAssertEqual(try restart.targets().count, 1, file: file, line: line); XCTAssertEqual(vaultLog, "", file: file, line: line); XCTAssertEqual(forgotten, [], file: file, line: line)
        XCTAssertEqual(readText(try restart.keyFile("mini.local")), "private", file: file, line: line)
    }

    func testRemovesTheAccessThereAndHereWithTheStoredPassword() throws {
        XCTAssertEqual(try remove("Mini.local"), "Removed mini.local.")
        XCTAssertEqual(readText(authorized), "ssh-rsa OTHER mine\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: rule.path))
        XCTAssertEqual(try restart.targets().count, 0); XCTAssertEqual(forgotten, ["mini.local"]); XCTAssertEqual(questions, [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent(".ssh").path), [])
        XCTAssertTrue(vaultLog.hasSuffix("secret forget --ignore-not-found -- authrestart::MINI.LOCAL\n"), vaultLog)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.appendingPathComponent(".ssh").path).sorted(), ["authorized_keys", "herdofmacs-authrestart.lock"])
    }
    func testTheRuleStaysWhileAnotherMachineUsesIt() throws {
        let other = rebootLine.replacingOccurrences(of: rebootBlob, with: "ANOTHERKEY")
        try atomicWrite(readText(authorized) + other, to: authorized)
        XCTAssertEqual(try remove(), "Removed mini.local.")
        XCTAssertEqual(readText(authorized), "ssh-rsa OTHER mine\n" + other); XCTAssertEqual(readText(rule), "rule")
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("sudo.log").path), "no password is needed")
    }
    func testAFailedSudoChangesNothing() throws {
        try atomicWrite("-v", to: target.appendingPathComponent("fail-sudo"))
        XCTAssertThrowsError(try remove()) { XCTAssertTrue("\($0)".contains("the stored one did not work"), "\($0)") }
        try atomicWrite("", to: directory.appendingPathComponent("locked"))
        XCTAssertThrowsError(try remove()) { XCTAssertTrue("\($0)".contains("in a terminal")) }
        try FileManager.default.removeItem(at: directory.appendingPathComponent("locked"))
        try assertUntouched()
    }
    func testAnUnreachableMachineIsKeptUnlessItIsGone() throws {
        login = ProcessResult(status: 255, output: "ssh: connect to host mini.local port 22: Operation timed out")
        XCTAssertThrowsError(try remove()) { XCTAssertTrue("\($0)".contains("Operation timed out")); XCTAssertTrue("\($0)".contains("--force")) }
        answers = [0, 0]
        XCTAssertTrue(try remove(canAsk: true).contains("Nothing was changed")); XCTAssertEqual(questions, ["Remove mini.local?", "What happened to mini.local?"])
        answers = [1]
        XCTAssertEqual(try remove(canAsk: true), "Nothing was changed.")
        XCTAssertThrowsError(try remove(canAsk: true))
        try assertUntouched()
        XCTAssertTrue(try remove(force: true).contains("Nothing was removed on mini.local"))
        XCTAssertTrue(readText(authorized).contains(rebootBlob)); XCTAssertEqual(try restart.targets().count, 0); XCTAssertEqual(forgotten, ["mini.local"])
    }
    func testAWipedMachineCanBeForgottenFromTheQuestion() throws {
        login = ProcessResult(status: 255, output: "REMOTE HOST IDENTIFICATION HAS CHANGED!"); answers = [0, 1]
        XCTAssertTrue(try remove(canAsk: true).hasPrefix("Removed mini.local."))
        XCTAssertTrue(said.contains("the login key that herd installed")); XCTAssertTrue(said.contains("its keys still work when it is back")); XCTAssertEqual(try restart.targets().count, 0)
    }
    func testTheUsersOwnKeyAndSecretStay() throws {
        try restart.remember(.init(host: "mini.local", user: "admin", passwordSecret: "my::PASSWORD"))
        XCTAssertTrue(try remove().contains("Kept my::PASSWORD"))
        XCTAssertEqual(readText(authorized), "ssh-rsa OTHER mine\nssh-rsa \(loginBlob) laptop\n"); XCTAssertEqual(vaultLog, "")
    }
    func testAVaultThatCannotForgetIsAnErrorWithTheCommandToRun() throws {
        try atomicWrite(readText(authorized) + rebootLine.replacingOccurrences(of: rebootBlob, with: "ANOTHERKEY"), to: authorized)
        try atomicWrite("", to: directory.appendingPathComponent("locked"))
        XCTAssertThrowsError(try remove()) { XCTAssertTrue("\($0)".contains("secret forget authrestart::MINI.LOCAL"), "\($0)") }
        XCTAssertEqual(try restart.targets().count, 0)
    }
    func testAHostThatWasOnlyUsedIsForgottenAndAnUnknownOneIsAnError() throws {
        XCTAssertTrue(try remove("build-box", others: ["me@build-box"]).contains("Forgot build-box")); XCTAssertEqual(forgotten, ["build-box"])
        XCTAssertThrowsError(try remove("laptop")) { XCTAssertTrue("\($0)".contains("herd remove client")) }
        XCTAssertEqual(runner.calls.count, 0)
        answers = [1]
        XCTAssertTrue(try remove(nil, others: ["me@build-box"]).contains("Forgot build-box")); XCTAssertEqual(questions, ["Remove which machine?"])
    }
}
