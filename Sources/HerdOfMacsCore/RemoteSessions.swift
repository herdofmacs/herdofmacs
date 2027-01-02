import CProcess
import Foundation

/// Opens tmux sessions on another Mac or SSH host, and reconnects after sleep or network loss.
/// Attaching needs only SSH and tmux there. Starting an agent uses the host's own `herd` when it has one.
struct RemoteSessions {
    let runner: Running
    var cancelled: () -> Bool = { mv_cancelled() != 0 }
    /// Waits before the next attempt, and returns early on Ctrl-C.
    var wait: () -> Void = { for _ in 0..<20 where mv_cancelled() == 0 { Thread.sleep(forTimeInterval: 0.1) } }
    var say: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    var choose: ([String], [String], String) throws -> Int = { try promptForChoice($0, notes: $1, question: $2) }
    /// The machines that answered a `--machine` before, one per line and as typed: SSH may need that user.
    var hostsFile: URL?
    /// `user@host` of each machine that `herd add machine` saved.
    var added: [String] = []

    /// A dead link is found in about 10 seconds. BatchMode stops a retry from asking for a password.
    static let options = ["-o", "BatchMode=yes", "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2"]
    /// Leaves the alternate screen, stops mouse and paste modes and shows the cursor: tmux could not do it.
    static let restoreTerminal = "\u{1B}[?1049l\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[?25h\n"

    // shortcut: a quote or backslash is refused, because the remote login shell may be fish,
    // which reads them differently inside quotes. Escape per shell if such names are needed.
    static func word(_ text: String) throws -> String {
        guard !text.isEmpty, text.rangeOfCharacter(from: CharacterSet(charactersIn: "'\\").union(.controlCharacters)) == nil else {
            throw VitalsError("\(text.isEmpty ? "An empty value" : text) cannot be sent to another machine: it has a quote, a backslash or a control character")
        }
        return "'\(text)'"
    }
    /// SSH gives the remote shell one string. A plain SSH command gets no Homebrew path on macOS,
    /// so the words run in the account's login shell.
    static func remote(_ words: [String]) -> String {
        "exec \"$SHELL\" -lc '" + words.joined(separator: " ").replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
    static func checked(_ host: String) throws -> String {
        guard !host.isEmpty, !host.hasPrefix("-"), host.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw VitalsError("Not a host: \(host)")
        }
        return host
    }
    /// Runs without the terminal and returns what the host printed.
    private func ask(_ host: String, _ words: [String]) throws -> ProcessResult {
        let result = try runner.run(Invocation(executable: "ssh", arguments: Self.options + ["--", host, Self.remote(words)], timeout: 30))
        guard result.status != 255 else {
            throw VitalsError("Cannot connect to \(host) without a prompt. Check that `ssh \(host)` works with a key.\n\(result.output.suffix(500))")
        }
        remember(host)
        return result
    }
    var answered: [String] { hostsFile.map { readText($0).split(separator: "\n").map(String.init) } ?? [] }
    /// `studio` and `me@studio` are one machine.
    private static func machine(_ host: String) -> String { host.components(separatedBy: "@").last!.lowercased() }
    var hosts: [String] {
        let answered = answered
        return answered + added.filter { login in !answered.contains { Self.machine($0) == Self.machine(login) } }
    }
    /// A bare host gets the account that it was added with.
    func login(_ host: String) throws -> String {
        let host = try Self.checked(host)
        return host.contains("@") ? host : added.first { Self.machine($0) == host.lowercased() } ?? host
    }
    func remember(_ host: String) {
        guard let hostsFile, !answered.contains(host) else { return }
        var saved = answered
        if let same = saved.firstIndex(where: { Self.machine($0) == Self.machine(host) }) { saved[same] = host } else { saved.append(host) }
        do { try atomicWrite(saved.joined(separator: "\n") + "\n", to: hostsFile) } catch { log("Cannot remember \(host)", error: error) }
    }
    func forget(_ host: String) {
        guard let hostsFile else { return }
        let kept = answered.filter { Self.machine($0) != Self.machine(host) }
        do { try atomicWrite(kept.map { $0 + "\n" }.joined(), to: hostsFile) } catch { log("Cannot forget \(host)", error: error) }
    }
    /// herd's sessions first, then the others, each by name.
    static func ordered(_ listing: String) -> [(session: String, agent: String)] {
        // The prefix skips anything the login shell's profile prints.
        let rows = listing.components(separatedBy: "\n").filter { $0.hasPrefix("herd:") }.map { row -> (session: String, agent: String) in
            let fields = row.dropFirst(5).components(separatedBy: "|")
            return (fields.dropLast().joined(separator: "|"), fields.last ?? "")
        }
        return rows.filter { Sessions.agents.contains($0.agent) }.sorted { $0.session < $1.session }
            + rows.filter { !Sessions.agents.contains($0.agent) }.sorted { $0.session < $1.session }
    }
    func sessions(_ host: String) throws -> [(session: String, agent: String)] {
        // tmux fails when no server runs, which means no sessions.
        Self.ordered(try ask(host, ["tmux", "list-sessions", "-F", "'herd:#{session_name}|#{@rc_agent}'"]).output)
    }

    /// This machine's list, then one for each known machine. One that does not answer gets a line instead.
    func listAll(here: String) -> String {
        let hosts = hosts, lock = NSLock()
        guard !hosts.isEmpty else { return "This machine\n\(here)\n\nherd knows no other machine yet. Name one once: herd list sessions --machine <host>" }
        var lists = Array(repeating: "", count: hosts.count)
        DispatchQueue.concurrentPerform(iterations: hosts.count) { index in
            let text: String
            do { text = try list(host: hosts[index]) } catch {
                text = "Not reachable: " + ("\(error)".split(separator: "\n").last.map(String.init) ?? "")
            }
            lock.lock(); lists[index] = text; lock.unlock()
        }
        return (["This machine\n\(here)"] + zip(hosts, lists).map { "\($0)\n\($1)" }).joined(separator: "\n\n")
    }

    /// What the host's own `herd list sessions` prints. Without herd there, its tmux sessions.
    func list(host: String) throws -> String {
        let host = try login(host)
        if try ask(host, ["command", "-v", "herd"]).succeeded {
            // Versions before the verbs know only this spelling.
            let own = try ask(host, ["herd", "list-sessions"])
            guard own.succeeded else { throw VitalsError("herd list sessions failed on \(host): \(own.output.suffix(500))") }
            return own.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let found = try sessions(host)
        return found.isEmpty ? "No tmux sessions on \(host)." : "tmux sessions on \(host), where herd is not installed:\n"
            + ReportBlock.table([["Session", "Agent"]] + found.map { [$0.session, $0.agent.isEmpty ? "none" : $0.agent] }).plain
    }

    /// Without a host, a name means this machine. Without both, asks which machine once another is known.
    func attach(host: String?, name: String?) throws -> Int32 {
        var host = host
        if host == nil, name == nil, !hosts.isEmpty {
            let hosts = hosts, picked = try choose(["This machine"] + hosts, [], "Which machine?")
            if picked > 0 { host = hosts[picked - 1] }
        }
        guard let host = try host.map(login) else { return try attachHere(name) }
        let session: String
        if let name {
            guard try ask(host, ["tmux", "has-session", "-t", Self.word("=" + name)]).succeeded else {
                throw VitalsError("No tmux session named \(name) on \(host). Run herd connect session --machine \(host) to choose one.")
            }
            session = name
        } else {
            let found = try sessions(host)
            guard !found.isEmpty else { throw VitalsError("No tmux sessions on \(host).") }
            session = try choose(found, "Which session on \(host)?")
        }
        // The host answered above, so from here a failed connection is a lost one and is tried again.
        let arguments = ["-t"] + Self.options + ["--", host, Self.remote(["tmux", "attach-session", "-t", try Self.word("=" + session)])]
        var retried = false
        while true {
            let status = try runner.run(Invocation(executable: "ssh", arguments: arguments, timeout: 0, interactive: true)).status
            if cancelled() { return status }
            guard status == 255 else {
                if retried && status != 0 { say("\(session) did not open again on \(host); it may have ended.") }
                return status
            }
            if isatty(STDOUT_FILENO) != 0 { FileHandle.standardOutput.write(Data(Self.restoreTerminal.utf8)) }
            say("Connection to \(host) lost. Retrying every 2 s. Ctrl-C to stop.")
            retried = true
            wait()
            if cancelled() { return 130 }
        }
    }

    private func choose(_ found: [(session: String, agent: String)], _ question: String) throws -> String {
        found[try choose(found.map(\.session), found.map { "  (\($0.agent.isEmpty ? "tmux" : $0.agent))" }, question)].session
    }
    private func attachHere(_ name: String?) throws -> Int32 {
        // tmux fails when no server runs, which means no sessions.
        let found = Self.ordered(try runner.run(Invocation(executable: "tmux", arguments: ["list-sessions", "-F", "herd:#{session_name}|#{@rc_agent}"])).output)
        guard !found.isEmpty else { throw VitalsError("No tmux sessions on this machine.") }
        let session = try name ?? choose(found, "Which session?")
        guard found.contains(where: { $0.session == session }) else { throw VitalsError("No tmux session named \(session) on this machine. Run herd connect session to choose one.") }
        return try runner.run(Invocation(executable: "tmux", arguments: ["attach-session", "-t", "=" + session], timeout: 0, interactive: true)).status
    }

    /// Starts an agent on the host and returns its tmux session.
    func start(host: String, agent: String, directory: String?, name: String?) throws -> String {
        let host = try login(host)
        guard Sessions.agents.contains(agent) else { throw VitalsError("Unknown agent") }
        if let name, !Sessions.validName(name) { throw VitalsError("Session names accept letters, digits, - and _; maximum 40 characters") }
        guard try ask(host, ["command", "-v", "herd"]).succeeded else { return try startPlain(host: host, agent: agent, directory: directory, name: name) }
        let before = name == nil ? try sessions(host).map(\.session) : []
        // The host's herd keeps its own rules: trusted folders, the session limit and worktrees. It may ask which folder.
        let words = try ["herd", "new-session", "--agent", agent] + (name.map { ["--name", $0] } ?? []) + (directory.map { [try Self.word($0)] } ?? [])
        let status = try runner.run(Invocation(executable: "ssh", arguments: ["-t"] + Self.options + ["--", host, Self.remote(words)], timeout: 0, interactive: true)).status
        guard status == 0 else { throw VitalsError("herd new session failed on \(host) (status \(status))." + (name == nil ? "" : " A name needs the same version of herd there.")) }
        if let name { return "\(name)-\(agent)" }
        let new = try sessions(host).map(\.session).filter { !before.contains($0) && $0.hasSuffix("-" + agent) }
        guard new.count == 1 else { throw VitalsError("The session started, but herd cannot tell which one it is. Run herd connect session --machine \(host) to choose it.") }
        return new[0]
    }
    /// Without herd on the host there is no trust check, session limit, worktree or folder picker.
    private func startPlain(host: String, agent: String, directory: String?, name: String?) throws -> String {
        guard let directory else {
            throw VitalsError("herd is not installed on \(host), so it cannot ask which folder. Pass one: herd new session --machine \(host) --agent \(agent) <directory>")
        }
        let folder = URL(fileURLWithPath: directory).lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression).prefix(26)
        let name = name ?? String(folder), session = "\(name)-\(agent)"
        guard Sessions.validName(name) else { throw VitalsError("Pass a session name: herd cannot make one from \(directory)") }
        say("herd is not installed on \(host); starting a plain session.")
        // Quoted text is not expanded on the host, so `~/` becomes its home folder here.
        let path = Sessions.tmuxArgument(directory)
        let folderWord = try path.hasPrefix("~/") ? "\"$HOME\"" + Self.word(String(path.dropFirst())) : Self.word(path)
        // Codex gets no `--remote`: herd cannot check the host's app-server socket from here.
        let command = agent == "claude" ? ["claude", "--name", name, "--rc", name] : ["codex", "-C", folderWord]
        let option = ["';'", "set-option", "-t", "'=\(session):'"]
        // tmux expands `#` in `-c`.
        let result = try ask(host, ["tmux", "new-session", "-d", "-s", session, "-c", folderWord.replacingOccurrences(of: "#", with: "##")] + command
                             + option + ["@rc_agent", agent] + option + ["@rc_dir", folderWord] + option + ["@rc_worktree", "0"]
                             + option + ["status-left-length", "50"])
        guard result.succeeded else { throw VitalsError("Cannot start \(agent) on \(host): \(result.output.suffix(500))") }
        return session
    }
}
