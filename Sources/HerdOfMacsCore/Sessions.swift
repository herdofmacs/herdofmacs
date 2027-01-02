import Foundation

struct Sessions {
    let paths: Paths
    let settings: Settings
    let runner: Running
    var environment = ProcessInfo.processInfo.environment
    static let agents = ["claude", "codex"]
    /// Socket path, method and parameters of one Codex app-server request.
    var codexRequest: (String, String, [String: Any]) async throws -> [String: Any] = CodexRemoteControl.request
    var now: () -> Date = { Date() }
    var root: URL {
        let configured = settings.remote_control?.projects_dir ?? paths.home.path + "/git"
        let expanded = configured == "~" ? paths.home.path : (configured.hasPrefix("~/") ? paths.home.path + String(configured.dropFirst()) : configured)
        return URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
    }
    static func validName(_ name: String) -> Bool { name.range(of: #"^[A-Za-z0-9_-]{1,40}$"#, options: .regularExpression) != nil }
    func resolve(_ project: String) throws -> URL {
        let segments = project.split(separator: "/", omittingEmptySubsequences: false)
        guard segments.count >= 2, segments.allSatisfy({ $0 != "." && $0 != ".." && $0.range(of: #"^[A-Za-z0-9._-]+$"#, options: .regularExpression) != nil }) else {
            throw VitalsError("Use owner/repo (or a deeper folder). /list_directories lists the choices.")
        }
        var directory = root
        for segment in segments {
            let children = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            let matches = children.filter { $0.lastPathComponent.lowercased() == segment.lowercased() }
            if let exact = matches.first(where: { $0.lastPathComponent == String(segment) }) { directory = exact }
            else if matches.count == 1 { directory = matches[0] }
            else { throw VitalsError("Missing or ambiguous project folder: \(project)") }
            let real = directory.resolvingSymlinksInPath().standardizedFileURL
            guard real.path.hasPrefix(root.path + "/") else { throw VitalsError("Project escapes the configured projects directory") }
            directory = real
        }
        return directory
    }
    /// Any existing folder on this Mac, for a session started from a terminal.
    func directory(_ path: String) throws -> URL {
        let expanded = path == "~" || path.hasPrefix("~/") ? paths.home.path + path.dropFirst() : path
        let directory = URL(fileURLWithPath: expanded).resolvingSymlinksInPath().standardizedFileURL
        var isDirectory: ObjCBool = false
        guard !path.isEmpty, FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue,
              directory.path.rangeOfCharacter(from: .controlCharacters) == nil else { throw VitalsError("Not a directory: \(path)") }
        return directory
    }
    func abbreviated(_ path: String) -> String {
        path == paths.home.path || path.hasPrefix(paths.home.path + "/") ? "~" + path.dropFirst(paths.home.path.count) : path
    }
    func tmux(_ args: [String], disclaim: Bool = false) throws -> String { try runner.output("tmux", args, disclaim: disclaim) }
    /// Only sessions that herd started, which carry `@rc_agent`. The user's own tmux sessions are left alone.
    func rows() -> [String] {
        ((try? tmux(["list-sessions", "-F", "#{session_name}|#{session_created}|#{@rc_dir}|#{pane_dead}|#{@rc_agent}|#{@rc_worktree}"])) ?? "")
            .components(separatedBy: "\n").filter { Self.agents.contains(Self.identity($0).agent) }
    }
    /// The tmux session ends in the agent's name. The agents' apps show the name without it.
    private static func identity(_ row: String) -> (session: String, name: String, agent: String) {
        let fields = row.components(separatedBy: "|"), agent = fields.count >= 6 ? fields[fields.count - 2] : ""
        return (fields[0], fields[0].hasSuffix("-" + agent) ? String(fields[0].dropLast(agent.count + 1)) : fields[0], agent)
    }
    func exists(_ name: String) -> Bool {
        Self.agents.contains { (try? tmux(["has-session", "-t", "=\(name)-\($0)"])) != nil }
    }
    /// `<folder>-<MMDD>`, with the hour, minute and second added only while the shorter name is taken.
    /// Names of ended sessions stay taken for the day, because Claude reopens a worktree of the same name.
    private func generatedName(_ directory: URL) throws -> String {
        let formatter = DateFormatter(); formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "MMdd-HHmmss"
        let time = formatter.string(from: now())
        let folder = directory.lastPathComponent.replacingOccurrences(of: "[^A-Za-z0-9_-]", with: "_", options: .regularExpression).prefix(26)
        let file = paths.data.appendingPathComponent("session_names")
        let used = readText(file).components(separatedBy: "\n").filter { $0.contains("-" + time.prefix(4)) }
        guard let name = [4, 7, 9, 11].lazy.map({ "\(folder)-\(time.prefix($0))" }).first(where: { !used.contains($0) && !exists($0) }) else {
            throw VitalsError("A session in \(directory.lastPathComponent) started less than a second ago. Try again.")
        }
        try atomicWrite((used + [name]).joined(separator: "\n"), to: file)
        return name
    }
    func binary(_ agent: String) -> String { Self.binary(agent, home: paths.home, environment: environment) }
    static func binary(_ agent: String, home: URL, environment: [String: String]) -> String {
        if let binary = environment[agent == "claude" ? "HERDOFMACS_CLAUDE_BIN" : "HERDOFMACS_CODEX_BIN"] { return binary }
        #if os(macOS)
        return agent == "claude" ? home.path + "/.local/bin/claude" : "/opt/homebrew/bin/codex"
        #else
        return agent // Found on PATH.
        #endif
    }
    func requireRemoteControl() throws {
        guard settings.remoteControlEnabled else { throw VitalsError("Remote Control is disabled in config.yaml.") }
    }

    func requireCodexServer() async throws -> String {
        guard let version = try? runner.output(binary("codex"), ["app-server", "daemon", "version"], timeout: 20),
              let server = commandJSON(version), server["status"] as? String == "running",
              let socket = server["socketPath"] as? String, socket.hasPrefix("/"),
              socket.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw VitalsError("No running Codex app-server. Check codex app-server daemon version on the Mac.")
        }
        guard let status = try? await codexRequest(socket, "remoteControl/status/read", [:])["status"] as? String else {
            throw VitalsError("Could not verify Remote Control on the Codex app-server.")
        }
        guard status == "connected" else {
            throw VitalsError("Codex Remote Control is not connected. Check Remote Control on the Mac.")
        }
        return socket
    }
    /// Names the conversation that Codex opened in `directory` and makes the Codex app list it.
    /// Codex hides a conversation until it has a message or a goal. A paused goal starts no turn,
    /// and the conversation stays listed after the goal is cleared.
    private func listInCodexApp(_ name: String, socket: String, directory: URL, worktree: Bool, known: [String], wait: Int) async throws -> Bool {
        for attempt in 0...wait {
            if attempt > 0 { try await Task.sleep(nanoseconds: 1_000_000_000) }
            var opened: [String] = []
            for id in (try? await codexRequest(socket, "thread/loaded/list", [:])["data"] as? [String]) ?? [] where !known.contains(id) {
                let thread = try? await codexRequest(socket, "thread/read", ["threadId": id])["thread"] as? [String: Any]
                guard let path = thread?["cwd"] as? String else { continue }
                // Codex puts a worktree in a folder of its own, under the same last component.
                if worktree ? URL(fileURLWithPath: path).lastPathComponent == directory.lastPathComponent : path == directory.path { opened.append(id) }
            }
            guard let id = opened.first else { continue }
            guard opened.count == 1,
                  (try? await codexRequest(socket, "thread/name/set", ["threadId": id, "name": name])) != nil,
                  (try? await codexRequest(socket, "thread/goal/set", ["threadId": id, "objective": "Started by herd", "status": "paused"])) != nil
            else { return false }
            _ = try? await codexRequest(socket, "thread/goal/clear", ["threadId": id])
            return true
        }
        return false
    }

    // MARK: Trust

    /// Folders the agent has been trusted in, as standardized absolute paths.
    /// Claude and Codex both match the exact folder (trusting a parent does
    /// not cover its children), and `claude --worktree` refuses untrusted
    /// folders outright. herd only reads these records; it never
    /// answers a trust prompt.
    func trusted(_ agent: String) -> Set<String> {
        var paths = Set<String>()
        if agent == "claude" {
            let file = environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0).appendingPathComponent(".claude.json") }
                ?? self.paths.home.appendingPathComponent(".claude.json")
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let projects = object["projects"] as? [String: Any] else { return [] }
            for (path, value) in projects where (value as? [String: Any])?["hasTrustDialogAccepted"] as? Bool == true { paths.insert(path) }
        } else {
            let home = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? self.paths.home.appendingPathComponent(".codex")
            var section: String?
            for raw in readText(home.appendingPathComponent("config.toml")).components(separatedBy: "\n") {
                let line = raw.trimmingCharacters(in: .whitespaces)
                if line.hasPrefix("[") {
                    section = capture(#"^\[projects\."([^"]+)"\]$"#, in: line) ?? capture(#"^\[projects\.'([^']+)'\]$"#, in: line)
                } else if let current = section, capture(#"^trust_level\s*=\s*["']trusted["']"#, in: line, group: 0) != nil {
                    paths.insert(current)
                }
            }
        }
        return Set(paths.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().standardizedFileURL.path })
    }
    func isTrusted(_ agent: String, _ directory: URL) -> Bool { trusted(agent).contains(directory.path) }
    /// Trusted folders under the projects directory, as owner/repo paths that
    /// resolve() accepts. Worktrees and other hidden folders are left out.
    func trustedProjects(_ agent: String) -> [String] {
        trusted(agent).compactMap { path -> String? in
            guard path.hasPrefix(root.path + "/") else { return nil }
            let relative = String(path.dropFirst(root.path.count + 1))
            let segments = relative.split(separator: "/")
            guard segments.count >= 2, !segments.contains(where: { $0.hasPrefix(".") }),
                  (try? resolve(relative))?.path == path else { return nil }
            return relative
        }.sorted { $0.lowercased() < $1.lowercased() }
    }
    /// Every trusted folder that still exists, wherever it is on this Mac.
    /// Worktrees and other hidden folders are left out.
    func trustedDirectories(_ agent: String) -> [String] {
        trusted(agent).filter { !$0.contains("/.") && (try? directory($0)) != nil }.map(abbreviated).sorted { $0.lowercased() < $1.lowercased() }
    }
    func chooseDirectory(_ agent: String, input: Int32 = STDIN_FILENO) throws -> String {
        let choices = trustedDirectories(agent)
        guard !choices.isEmpty else {
            throw VitalsError("No folders are trusted for \(agentName(agent)) yet. Pass one: herd new session --agent \(agent) <directory>")
        }
        if let refusal = promptRefusal(input: input) {
            throw VitalsError("\(refusal). Specify a directory. Trusted for \(agentName(agent)):\n" + choices.map { "  " + $0 }.joined(separator: "\n"))
        }
        return choices[try promptForChoice(choices, question: "Start \(agentName(agent)) in which folder?", input: input)]
    }
    func agentName(_ agent: String) -> String { agent == "claude" ? "Claude" : "Codex" }
    func trustHint(_ agent: String) -> String {
        "To add a folder, run \(agent) once in it on the Mac and accept its trust prompt."
    }
    func start(agent: String, project: String, requestedName: String?, ack: (String) async throws -> Void) async throws -> BotReply {
        try requireRemoteControl()
        let directory = try resolve(project)
        guard isTrusted(agent, directory) else {
            throw VitalsError("\(project) isn't trusted for \(agentName(agent)) yet, so it would stop at the trust prompt. " +
                              "/list_directories shows the trusted folders. \(trustHint(agent))")
        }
        return try await start(agent: agent, directory: directory, label: project, requestedName: requestedName, attended: false, ack: ack)
    }
    /// `attended` means that someone can attach to the session and answer the
    /// agent's trust or sign-in prompt, so a waiting session is kept.
    func start(agent: String, directory: URL, label: String, requestedName: String?, attended: Bool, ack: (String) async throws -> Void) async throws -> BotReply {
        guard Self.agents.contains(agent) else { throw VitalsError("Unknown agent") }
        try requireRemoteControl()
        let trusted = isTrusted(agent, directory)
        if let requestedName, !Self.validName(requestedName) { throw VitalsError("Session names accept letters, digits, - and _; maximum 40 characters") }
        guard rows().count < settings.sessionLimit else { throw VitalsError("Session limit reached; end one with /kill_session") }
        if let requestedName, exists(requestedName) { throw VitalsError("Session \(requestedName) already exists") }
        let wantsWorktree = settings.worktreeMode == "always" || (settings.worktreeMode == "named" && requestedName != nil)
        let isGit = (try? runner.output("git", ["rev-parse", "--git-dir"], directory: directory)) != nil
        // `claude --worktree` refuses an untrusted folder instead of asking about it.
        let worktree = wantsWorktree && isGit && trusted
        try await ack("Starting \(agent) in \(label)…")
        let socket = agent == "codex" ? try await requireCodexServer() : ""
        let known = agent == "codex" ? try? await codexRequest(socket, "thread/loaded/list", [:])["data"] as? [String] : nil
        let name = try requestedName ?? generatedName(directory)
        let session = "\(name)-\(agent)"
        var command = [binary(agent)]
        if agent == "claude" {
            if worktree { command += ["--worktree", name] }
            // `--rc` names the session in the Claude app, and `--name` on this Mac.
            command += ["--name", name, "--rc", name]
        } else {
            // Codex refuses `--worktree` with `--remote`. Without it, Codex uses the same running server.
            if !worktree { command += ["--remote", "unix://" + socket] }
            command += ["-C", Self.tmuxArgument(directory.path)]
            if worktree { command += ["--worktree"] }
        }
        // tmux receives an argv vector, not an interpolated shell command. This call may
        // start the tmux server, and the agent must not get the app's permissions from it.
        _ = try tmux(["new-session", "-d", "-s", session, "-c", Self.tmuxArgument(directory.path).replacingOccurrences(of: "#", with: "##"), "-e", "PATH=\(ProcessRunner(environment: environment).environment["PATH"]!)"] + command +
                     [";", "set-option", "-t", "=\(session):", "remain-on-exit", "on",
                      ";", "set-option", "-t", "=\(session):", "@rc_dir", Self.tmuxArgument(directory.path),
                      ";", "set-option", "-t", "=\(session):", "@rc_agent", agent,
                      ";", "set-option", "-t", "=\(session):", "@rc_worktree", worktree ? "1" : "0",
                      // tmux shows 10 characters of the name by default.
                      ";", "set-option", "-t", "=\(session):", "status-left-length", "50"], disclaim: true)
        let wait = max(0, min(60, Int(environment["HERDOFMACS_RC_STARTUP_WAIT"] ?? "8") ?? 8))
        var pane = "", url: String?, waiting = false
        for second in 0..<wait {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            pane = (try? tmux(["capture-pane", "-p", "-J", "-t", "=\(session):", "-S", "-60"])) ?? ""
            let dead = (try? tmux(["display-message", "-p", "-t", "=\(session):", "#{pane_dead}"])) != "0"
            let blocker = agent == "codex" ? #"(trust|sign in|log in)"# : #"(trust the files|workspace trust|trust this|sign in|log in)"#
            let blocked = capture(blocker, in: pane) != nil
            if blocked && attended && !dead { waiting = true; break }
            if dead || blocked {
                _ = try? tmux(["kill-session", "-t", "=\(session)"])
                throw VitalsError("\(agent) did not start. Trust the folder or sign in locally if prompted.\n\(pane.suffix(1500))")
            }
            if agent == "claude" {
                url = capture(#"(https://claude\.ai/code\S*)"#, in: pane)
                if url != nil { break }
            } else if second >= 2 && !pane.isEmpty { break }
        }
        _ = try tmux(["set-option", "-t", "=\(session):", "remain-on-exit", "off"])
        func started(_ next: String) -> BotReply {
            BotReply(blocks: [.formatted([.text("Started \(agent) session "), .code(name),
                                          .text(" in \(label)\(worktree ? " (worktree)" : (isGit ? "" : " (no git, no worktree)")).\n\(next)")])])
        }
        if waiting || !trusted {
            return started("\(agentName(agent)) may ask you to trust the folder or sign in. Connect to answer:\n  tmux attach -t \(session)")
        }
        if agent == "claude" { return started(url ?? "Open it from claude.ai/code or the Claude app.") }
        if let known, try await listInCodexApp(name, socket: socket, directory: directory, worktree: worktree, known: known, wait: wait) {
            return started("Open it from the Codex app.")
        }
        return started("The Codex app shows it after its first message. Connect to send one:\n  tmux attach -t \(session)")
    }
    /// tmux reads an argument that ends in `;` as the end of a command.
    static func tmuxArgument(_ text: String) -> String { text.hasSuffix(";") ? text.dropLast() + "\\;" : text }
    func killChoices() -> [BotReply.Button] {
        rows().map { row -> BotReply.Button in
            let (_, name, agent) = Self.identity(row)
            return .init(text: "\(agentName(agent)): \(name)", data: "/kill_session \(agent)/\(name)")
        }.sorted { $0.data < $1.data }
    }
    func kill(_ name: String) throws -> String {
        guard let session = rows().map(Self.identity).first(where: { [$0.name, $0.session, "\($0.agent)/\($0.name)"].contains(name) })?.session else {
            throw VitalsError("No matching agent session; it may have already ended. Use /kill_session to refresh the list.")
        }
        _ = try tmux(["kill-session", "-t", "=\(session)"])
        return "Ended \(name). Conversations and any worktrees are retained by the agent."
    }
    func list() -> BotReply {
        let sessions = rows()
        guard !sessions.isEmpty else { return BotReply(text: "No agent sessions running.") }
        return BotReply(blocks: [.table([["Session", "Agent", "Started", "State", "Worktree", "Folder"]] + sessions.map { row in
            let fields = row.components(separatedBy: "|"), folder = fields[2..<(fields.count - 3)].joined(separator: "|"), end = Array(fields.suffix(3))
            let started = Double(fields[1]).map { Monitor.ago(now().timeIntervalSince1970 - $0) } ?? "unknown"
            return [fields[0], end[1], started, end[0] == "1" ? "exited" : "running", end[2] == "1" ? "yes" : "no", abbreviated(folder)]
        })])
    }
    func directories() throws -> BotReply {
        var lines: [String] = []
        for agent in Self.agents {
            let projects = trustedProjects(agent).map { project -> String in
                let isGit = (try? runner.output("git", ["rev-parse", "--git-dir"], directory: root.appendingPathComponent(project))) != nil
                return "  " + project + (isGit ? "" : " (no git, no worktree)")
            }
            lines.append("\(agentName(agent)):" + (projects.isEmpty ? " none trusted yet" : ""))
            lines += projects
        }
        return BotReply(blocks: [.formatted([.text("Trusted folders in "), .code(abbreviated(root.path)), .text(":\n" + lines.joined(separator: "\n"))]),
                                 .paragraph(trustHint("claude (or codex)"))])
    }
}
