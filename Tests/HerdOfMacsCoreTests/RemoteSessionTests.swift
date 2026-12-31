import Foundation
import XCTest
@testable import HerdOfMacsCore

final class RemoteSessionTests: XCTestCase {
    let runner = RecordingRunner()
    var said: [String] = []
    var waits = 0
    /// Statuses of the attach attempts, in order. Other calls answer from `answers`, keyed by a word of the remote command.
    var attaches: [Int32] = []
    var answers: [String: ProcessResult] = [:]

    func remote(cancelled: @escaping () -> Bool = { false }, pick: Int = 0) -> RemoteSessions {
        runner.respond = { [self] invocation in
            let command = invocation.arguments.last!
            if invocation.interactive && command.contains("attach-session") { return ProcessResult(status: attaches.removeFirst(), output: "") }
            return answers.first { command.contains($0.key) }?.value ?? ProcessResult(status: 0, output: "")
        }
        return RemoteSessions(runner: runner, cancelled: cancelled, wait: { [self] in waits += 1 }, say: { [self] in said.append($0) },
                              choose: { _, _, _ in pick })
    }
    var attachCalls: [Invocation] { runner.calls.filter { $0.arguments.last!.contains("attach-session") } }

    func testReconnectsUntilTheSessionEndsCleanly() throws {
        attaches = [255, 255, 0]
        XCTAssertEqual(try remote().attach(host: "admin@studio", name: "work-claude"), 0)
        XCTAssertEqual(attachCalls.count, 3)
        XCTAssertEqual(waits, 2)
        XCTAssertEqual(said, Array(repeating: "Connection to admin@studio lost. Retrying every 2 s. Ctrl-C to stop.", count: 2))
        let call = attachCalls[0]
        XCTAssertEqual(call.executable, "ssh")
        XCTAssertEqual(call.timeout, 0)
        XCTAssertTrue(call.interactive)
        XCTAssertEqual(Array(call.arguments.suffix(3)), ["--", "admin@studio", #"exec "$SHELL" -lc 'tmux attach-session -t '\''=work-claude'\'''"#])
        XCTAssertTrue(call.arguments.contains("BatchMode=yes"))
        XCTAssertFalse(call.arguments.contains("-D"))
    }
    func testAHostThatNeverAnsweredIsNotRetried() {
        answers = ["has-session": ProcessResult(status: 255, output: "ssh: Could not resolve hostname studoi")]
        XCTAssertThrowsError(try remote().attach(host: "studoi", name: "work")) {
            XCTAssertTrue(String(describing: $0).contains("Could not resolve hostname"))
        }
        XCTAssertTrue(attachCalls.isEmpty)
    }
    func testAMissingSessionIsAnErrorAndNothingIsCreated() {
        answers = ["has-session": ProcessResult(status: 1, output: "can't find session: work")]
        XCTAssertThrowsError(try remote().attach(host: "studio", name: "work")) {
            XCTAssertTrue(String(describing: $0).contains("No tmux session named work on studio"))
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.last!.contains("new-session") })
    }
    func testASessionThatEndedDuringTheOutageStopsTheRetries() throws {
        attaches = [255, 1]
        XCTAssertEqual(try remote().attach(host: "studio", name: "work"), 1)
        XCTAssertEqual(said.last, "work did not open again on studio; it may have ended.")
    }
    func testCtrlCStopsTheRetries() throws {
        attaches = [255, 255]
        var cancelled = false
        let sessions = remote(cancelled: { cancelled })
        var waiting = sessions
        waiting.wait = { cancelled = true }
        XCTAssertEqual(try waiting.attach(host: "studio", name: "work"), 130)
        XCTAssertEqual(attachCalls.count, 1)
    }
    func testPickerShowsHerdSessionsFirstThenTheOthersByName() throws {
        let listing = "Welcome from a profile\nherd:work|\nherd:herd-codex|codex\nherd:scratch|\nherd:api-claude|claude\n"
        XCTAssertEqual(RemoteSessions.ordered(listing).map(\.session), ["api-claude", "herd-codex", "scratch", "work"])
        answers = ["list-sessions": ProcessResult(status: 0, output: listing)]
        attaches = [0]
        _ = try remote(pick: 2).attach(host: "studio", name: nil)
        XCTAssertTrue(attachCalls[0].arguments.last!.contains("=scratch"))
        answers = ["list-sessions": ProcessResult(status: 1, output: "no server running")]
        XCTAssertThrowsError(try remote().attach(host: "studio", name: nil)) { XCTAssertTrue(String(describing: $0).contains("No tmux sessions on studio")) }
    }
    func testStartUsesTheHostsHerdAndFindsTheNewSession() throws {
        var listings = ["herd:old-claude|claude\n", "herd:old-claude|claude\nherd:api-0102-claude|claude\n"]
        let sessions = remote()
        let respond = runner.respond
        runner.respond = { invocation in
            invocation.arguments.last!.contains("list-sessions") ? ProcessResult(status: 0, output: listings.removeFirst()) : try respond(invocation)
        }
        XCTAssertEqual(try sessions.start(host: "studio", agent: "claude", directory: "~/git/my api", name: nil), "api-0102-claude")
        let start = try XCTUnwrap(runner.calls.first { $0.arguments.last!.contains("herd new-session") })
        XCTAssertTrue(start.interactive)
        XCTAssertEqual(start.arguments.last, #"exec "$SHELL" -lc 'herd new-session --agent claude '\''~/git/my api'\'''"#)
        XCTAssertEqual(try sessions.start(host: "studio", agent: "codex", directory: "/tmp", name: "fix"), "fix-codex")
        XCTAssertEqual(runner.calls.last?.arguments.last, RemoteSessions.remote(["herd", "new-session", "--agent", "codex", "--name", "fix", "'/tmp'"]))
    }
    func testStartWithoutHerdOnTheHostStartsAPlainSession() throws {
        answers = ["command -v herd": ProcessResult(status: 1, output: "")]
        XCTAssertEqual(try remote().start(host: "studio", agent: "claude", directory: "~/git/my api", name: nil), "my_api-claude")
        XCTAssertEqual(said, ["herd is not installed on studio; starting a plain session."])
        let command = try XCTUnwrap(runner.calls.last).arguments.last!.replacingOccurrences(of: "'\\''", with: "'")
        XCTAssertTrue(command.contains(#"tmux new-session -d -s my_api-claude -c "$HOME"'/git/my api' claude --name my_api --rc my_api ';' set-option -t '=my_api-claude:' @rc_agent claude"#), command)
        XCTAssertEqual(try remote().start(host: "studio", agent: "codex", directory: "/srv/app", name: "fix"), "fix-codex")
        XCTAssertTrue(runner.calls.last!.arguments.last!.contains("codex -C"))
        XCTAssertThrowsError(try remote().start(host: "studio", agent: "claude", directory: nil, name: nil)) {
            XCTAssertTrue(String(describing: $0).contains("Pass one: herd new session --machine studio --agent claude <directory>"))
        }
    }
    func testListAsksTheHostsHerdOrItsTmux() throws {
        answers = ["herd list-sessions": ProcessResult(status: 0, output: "Agent sessions (name | created epoch | folder | exited | agent | worktree):\nanam-1231-claude|1798680519|/Users/admin/git/anam|0|claude|1\n")]
        XCTAssertTrue(try remote().list(host: "studio").hasSuffix("anam-1231-claude|1798680519|/Users/admin/git/anam|0|claude|1"))
        XCTAssertFalse(runner.calls.contains { $0.interactive })
        answers = ["command -v herd": ProcessResult(status: 1, output: ""), "tmux list-sessions": ProcessResult(status: 0, output: "herd:pantheon|\nherd:api-claude|claude\n")]
        XCTAssertEqual(try remote().list(host: "studio"), "tmux sessions on studio, where herd is not installed (name | agent):\napi-claude|claude\npantheon|")
        answers["tmux list-sessions"] = ProcessResult(status: 1, output: "no server running")
        XCTAssertEqual(try remote().list(host: "studio"), "No tmux sessions on studio.")
    }
    func testRefusesValuesTheRemoteShellCouldMisread() {
        for value in ["it's", "a\\b", "", "two\nlines"] { XCTAssertThrowsError(try RemoteSessions.word(value), value) }
        for host in ["-oProxyCommand=id", "", "a b"] { XCTAssertThrowsError(try remote().attach(host: host, name: "work"), host) }
        XCTAssertTrue(runner.calls.isEmpty)
    }
    func testRemoteCommandKeepsItsWordsThroughTwoShells() throws {
        let command = RemoteSessions.remote(["printf", "'%s|'", try RemoteSessions.word("=my session"), "\"$HOME\"" + (try RemoteSessions.word("/git/a#b")), "';'"])
        var real = ProcessRunner(environment: ["SHELL": "/bin/sh", "HOME": "/home/me", "PATH": "/usr/bin:/bin"])
        real.environment["HOME"] = "/home/me"
        XCTAssertEqual(try real.output("/bin/sh", ["-c", command]), "=my session|/home/me/git/a#b|;|")
    }
    func testASessionOnThisMachineOpensWithoutSSH() throws {
        let sessions = remote(pick: 1)
        runner.respond = { $0.arguments.first == "list-sessions" ? ProcessResult(status: 0, output: "herd:work|\nherd:api-claude|claude\n") : ProcessResult(status: 0, output: "") }
        XCTAssertEqual(try sessions.attach(host: nil, name: nil), 0)
        let call = try XCTUnwrap(runner.calls.last)
        XCTAssertEqual([call.executable] + call.arguments, ["tmux", "attach-session", "-t", "=work"])
        XCTAssertTrue(call.interactive && call.timeout == 0)
        XCTAssertThrowsError(try sessions.attach(host: nil, name: "api")) { XCTAssertTrue(String(describing: $0).contains("No tmux session named api on this machine")) }
        XCTAssertFalse(runner.calls.contains { $0.executable == "ssh" })
    }
}
