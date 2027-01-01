import Foundation
import XCTest
@testable import HerdOfMacsCore

/// Runs the generated scripts in the real shells. A shell that is not installed is skipped.
final class CompletionTests: XCTestCase {
    /// Words before the last one are complete; the last one is being typed.
    private let cases: [(line: String, expected: [String])] = [
        ("re", ["reboot", "remove", "restart"]),
        ("get t", ["thermals", "temps"]),
        ("list ", ["sessions", "machines", "clients", "directories", "outdated"]),
        ("list s --m", ["--machine"]),
        ("new session --agent ", ["claude", "codex"]),
        ("new session --agent c", ["claude", "codex"]),
        ("new sessions --a", ["--agent"]),
        ("reboot mini --d", ["--dry-run"]),
        ("add machine admin@mini --dis", ["--disallow-rebooting"]),
        ("install --d", ["--dry-run"]),
        ("run command run_", ["run_update"]),
        ("completions ", ["bash", "zsh", "fish"]),
        ("help comp", ["completions"]),
        ("check config --r", ["--repair"]),
        ("get status ", []),
        ("new session /usr/sha", ["/usr/share"]),
    ]
    private func output(_ shell: String, _ arguments: [String]) throws -> String {
        let runner = ProcessRunner(environment: ["HOME": NSTemporaryDirectory(), "PATH": "/opt/homebrew/bin:/usr/bin:/bin"])
        guard try runner.run(Invocation(executable: "/usr/bin/env", arguments: ["which", shell])).succeeded else { throw XCTSkip("\(shell) is not installed") }
        let result = try runner.run(Invocation(executable: "/usr/bin/env", arguments: [shell] + arguments))
        XCTAssertTrue(result.succeeded, result.output)
        return result.output
    }
    private func check(_ line: String, _ found: [String], _ expected: [String]) { XCTAssertEqual(found.map { $0.hasSuffix("/") ? String($0.dropLast()) : $0 }.sorted(), expected.sorted(), "herd \(line)") }

    func testBashCompletesVerbsNounsOptionsAndValues() throws {
        let script = try Completions.script("bash", for: Command.all)
        for shell in ["/bin/bash", "bash"] { // macOS has 3.2; Homebrew's is newer.
            for (line, expected) in cases {
                let words = ["herd"] + line.components(separatedBy: " ")
                let quoted = words.map { "'\($0)'" }.joined(separator: " ")
                let text = try output(shell, ["-c", script + "\nCOMP_WORDS=(\(quoted)); COMP_CWORD=\(words.count - 1); _herd; echo \"${COMPREPLY[*]}\""])
                check(line, text.split(whereSeparator: \.isWhitespace).map(String.init), expected)
            }
        }
    }
    func testFishCompletesVerbsNounsOptionsAndValues() throws {
        let script = try Completions.script("fish", for: Command.all)
        for (line, expected) in cases {
            let text = try output("fish", ["--no-config", "-c", script + "\ncomplete -C 'herd \(line)'"])
            check(line, text.split(separator: "\n").map { String($0.prefix { $0 != "\t" }) }, expected)
        }
    }
    /// zsh's completion functions need a terminal, so these stand-ins print what `_herd` offers.
    func testZshCompletesVerbsNounsOptionsAndValues() throws {
        let script = try Completions.script("zsh", for: Command.all), stubs = """
        compdef() { : }
        _describe() { print -rl -- "${(@P)2%%:*}" }
        _arguments() { print -rl -- "$words[1]:$CURRENT" "$@" }

        """
        func offered(_ line: String) throws -> [String] {
            let words = ["herd"] + line.components(separatedBy: " ")
            return try output("zsh", ["-f", "-c", stubs + script + "\nwords=(\(words.map { "'\($0)'" }.joined(separator: " "))); CURRENT=\(words.count); _herd"]).components(separatedBy: "\n").filter { !$0.isEmpty }
        }
        XCTAssertEqual(Set(try offered("re")), Set(Command.all.map(\.verb)))
        check("list ", try offered("list "), ["sessions", "machines", "clients", "directories", "outdated"])
        XCTAssertEqual(try offered("list s --m"), ["s:2", "--all", "--machine:host: "])
        XCTAssertEqual(try offered("new session --agent "), ["session:3", "--agent:claude|codex:(claude codex)", "--name:name: ", "--machine:host: ", ":directory:_directories"])
        XCTAssertEqual(try offered("install --d"), ["install:2", "--dry-run", "--from-update"])
        XCTAssertEqual(try offered("completions "), ["completions:2", ":bash|zsh|fish:(bash zsh fish)"])
    }
    func testAnUnknownShellIsRefused() {
        XCTAssertThrowsError(try Completions.script("tcsh"))
        guard case .command(let command, let rest) = Command.match(["completions", "tcsh"]) else { return XCTFail() }
        XCTAssertThrowsError(try command.parse(rest)) { XCTAssertTrue(String(describing: $0).contains("must be bash or zsh or fish")) }
    }
}
