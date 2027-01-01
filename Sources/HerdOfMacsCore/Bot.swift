import Foundation
import CProcess

struct BotCommand {
    let group: String, name: String, arguments: String, description: String
    var menu: String { "\(name) - \(arguments.isEmpty ? "" : arguments + " — ")\(description)" }
    static let healthNames = Set(all.filter { $0.group == "Health" }.map(\.name))
    /// The same names as `herd`'s, with `_` for a space and without `get`. A test lists what only one side has.
    static let all: [BotCommand] = """
    Health|status||Health now, what is wrong or unusual, and sign-ins
    Health|vitals||Sensor readings, power use and network addresses
    Health|history|[N]|Last N checks and how now compares (default 5, max 20)
    Health|cpu||CPU and load trends over 24 hours
    Health|load||Load now and its trend over 24 hours
    Health|memory||Memory and swap trends over 24 hours
    Health|swap||Swap usage in GiB over 24 hours
    Health|thermals||Every named temperature sensor, and 24-hour trends
    Updates|run_update||Update software now and report the result when done
    Updates|update_log||Progress or result of the last update
    Updates|list_outdated||List available updates without installing them
    Agent sessions|new_session|[--agent <agent>] [--name <name>] [<owner>/<repo>]|Start Claude or Codex in a trusted folder
    Agent sessions|list_sessions||List running Claude and Codex sessions
    Agent sessions|kill_session|[name]|End a Claude or Codex session; with no name, pick one
    Agent sessions|list_directories||Trusted folders in ~/git you can start a session in
    Clients|list_clients||The Macs in this chat, their versions and when each was last connected
    Clients|remove_client||Pick a Mac to remove from this chat
    Help|help||List all commands
    """.split(separator: "\n").map {
        let fields = $0.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        return BotCommand(group: fields[0], name: fields[1], arguments: fields[2], description: fields[3])
    }
    static let newSession = Command("new", "session", [.init(name: "--agent", value: Sessions.agents.joined(separator: "|")), .init(name: "--name", value: "name")],
                                    operands: ["[<owner>/<repo>]"], text: "")
}

struct ParsedCommand: Equatable {
    let name: String
    let arguments: [String]
    /// Reads `/list_sessions`, and also `/list sessions`, `/list-sessions` and `/list s`.
    init(_ text: String) {
        // iPhones turn `--` into a dash.
        var words = text.split(whereSeparator: \.isWhitespace).map { $0.hasPrefix("—") ? "--" + $0.dropFirst() : String($0) }
        let command = (words.first ?? "").split(separator: "@", maxSplits: 1).first.map(String.init) ?? ""
        words = [command.hasPrefix("/") ? String(command.dropFirst()) : command] + words.dropFirst()
        if case .command(let found, let rest) = Command.match(words) { self.init(command: found.telegramName, rest); return }
        self.init(command: words[0], Array(words.dropFirst()))
    }
    init(command: String, _ arguments: [String]) {
        name = command.lowercased().replacingOccurrences(of: "[ -]", with: "_", options: .regularExpression)
        self.arguments = arguments
    }
    var inTerminal: Command? { Command.all.first { $0.telegramName == name } }
    /// `herd run update` does the work itself, where the bot's command starts the update job.
    /// `herd new session` takes any directory, where the bot's command takes trusted projects.
    var isSameInTerminal: Bool { BotCommand.all.contains { $0.name == name } && !["run_update", "new_session"].contains(name) }
    func validateArity(_ range: ClosedRange<Int>) throws {
        guard range.contains(arguments.count) else { throw VitalsError("Wrong arguments for /\(name); see /help") }
    }
}

/// A bot reply, optionally with inline buttons. A button's data is a
/// command line, dispatched like a typed command when it is tapped.
struct BotReply: Equatable, Codable {
    struct Button: Equatable, Codable { let text: String; let data: String }
    var text: String
    var buttons: [[Button]] = []
    var blocks: [ReportBlock] = []
    /// Telegram limits callback data to 64 bytes.
    static let maxButtonData = 64
    /// Plain-text form for the CLI, with each button as the command to type.
    var plain: String {
        ([text] + buttons.flatMap { $0 }.map { button in
            let command = ParsedCommand(button.data)
            // Only the bot has pages.
            let name = command.isSameInTerminal && !command.arguments.contains("--page") ? command.inTerminal?.name : nil
            let line = "  herd " + ([name ?? "run command \(command.name)"] + command.arguments).joined(separator: " ")
            // A command that holds only an ID, such as a Mac's, does not say what it is for.
            let named = button.text.split(separator: " ").last.map { line.lowercased().contains($0.lowercased()) } ?? true
            return named ? line : line + "  # " + button.text
        }).joined(separator: "\n")
    }
}
extension BotReply {
    init(blocks: [ReportBlock]) { self.init(text: blocks.map(\.plain).joined(separator: "\n\n"), blocks: blocks) }
    /// Text about a Mac, whose name Telegram shows in bold.
    init(naming name: String, _ text: String, buttons: [[Button]] = []) { self.init(text: text, buttons: buttons, blocks: [.naming(name, text)]) }
}

struct CommandDispatcher {
    let paths: Paths
    let settings: Settings
    let runner: Running
    var sessions: Sessions { Sessions(paths: paths, settings: settings, runner: runner) }
    /// Pickers use ordinary commands, so taps receive the same authorization
    /// and validation as typed commands. Page numbers are one-based.
    func reply(_ command: ParsedCommand, ack: (String) async throws -> Void) async throws -> BotReply {
        if BotCommand.healthNames.contains(command.name) { return try healthReply(command) }
        if Machines.commands.contains(command.name) { return try machinesReply(command) }
        guard ["new_session", "kill_session"].contains(command.name) else { return try await dispatch(command, ack: ack) }
        var requestedPage = 1, words = command.arguments
        if let flag = words.firstIndex(of: "--page") {
            guard flag == words.count - 2, let page = Int(words[flag + 1]), page > 0 else { throw VitalsError("Page must be a positive integer") }
            requestedPage = page
            words.removeLast(2)
        }
        let choices: [BotReply.Button]
        let title: String
        if command.name == "kill_session" {
            guard words.isEmpty else { return try await dispatch(command, ack: ack) }
            choices = sessions.killChoices()
            guard !choices.isEmpty else { return BotReply(text: "No agent sessions running.") }
            title = "End which agent session?"
        } else {
            let given: Command.Arguments
            do { given = try BotCommand.newSession.parse(words) } catch let error as UsageError {
                throw VitalsError("\(error.problem). Use /new_session \(BotCommand.all.first { $0.name == command.name }?.arguments ?? "")")
            }
            try sessions.requireRemoteControl()
            guard let agent = given["--agent"] else {
                let buttons = Sessions.agents.map { [BotReply.Button(text: sessions.agentName($0), data: (["/new_session", "--agent", $0] + words).joined(separator: " "))] }
                guard buttons.allSatisfy({ $0[0].data.utf8.count <= BotReply.maxButtonData }) else {
                    throw VitalsError("This is too long for a button. Add --agent \(Sessions.agents.joined(separator: " or --agent "))")
                }
                return BotReply(text: "Start which agent?", buttons: buttons)
            }
            if let project = given.operands.first {
                return try await sessions.start(agent: agent, project: project, requestedName: given["--name"], ack: ack)
            }
            let projects = sessions.trustedProjects(agent)
            guard !projects.isEmpty else {
                return Self.markingFolder("No folders in ~/git are trusted for \(sessions.agentName(agent)) yet, so a session would stop at the trust prompt. " + sessions.trustHint(agent))
            }
            choices = projects.map { BotReply.Button(text: $0, data: (["/new_s"] + words + [$0]).joined(separator: " ")) }
            title = "Start a \(sessions.agentName(agent)) session in which folder? (trusted folders in ~/git)"
        }
        let pageSize = 8
        let pageCount = (choices.count - 1) / pageSize + 1
        let page = min(requestedPage, pageCount)
        let start = (page - 1) * pageSize
        var text = title + (pageCount > 1 ? "\nPage \(page) of \(pageCount)" : "")
        var buttons: [[BotReply.Button]] = []
        for choice in choices[start..<min(start + pageSize, choices.count)] {
            if choice.data.utf8.count <= BotReply.maxButtonData { buttons.append([choice]) }
            else { text += "\nToo long for a button; type \(choice.data.replacingOccurrences(of: "/new_s ", with: "/new_session "))" }
        }
        let typed = (["/" + command.name] + words).joined(separator: " ")
        var navigation: [BotReply.Button] = []
        for (title, number) in [("Previous", page - 1), ("Next", page + 1)] where (1...pageCount).contains(number) {
            let data = "\(typed) --page \(number)"
            if data.utf8.count <= BotReply.maxButtonData { navigation.append(.init(text: title, data: data)) } else { text += "\n\(title): type \(data)" }
        }
        if !navigation.isEmpty { buttons.append(navigation) }
        return Self.markingFolder(text, buttons: buttons)
    }
    /// Telegram would show the `/git` in `~/git` as a command.
    private static func markingFolder(_ text: String, buttons: [[BotReply.Button]] = []) -> BotReply {
        BotReply(text: text, buttons: buttons, blocks: [.marking(.code("~/git"), in: text)])
    }
    private func dispatch(_ command: ParsedCommand, ack: (String) async throws -> Void) async throws -> BotReply {
        switch command.name {
        case "help", "start":
            return Self.markingFolder(BotCommand.all.map { "/\($0.name) \($0.arguments) — \($0.description)" }.joined(separator: "\n"))
        case "kill_session":
            try command.validateArity(1...1); return BotReply(text: try sessions.kill(command.arguments[0]))
        case "list_sessions": try command.validateArity(0...0); return sessions.list()
        case "list_directories": try command.validateArity(0...0); return try sessions.directories()
        case "run_update", "list_outdated", "update_log": return BotReply(text: try await run(command, ack: ack))
        default: return incomplete(command)
        }
    }
    /// Offers what fits a verb alone, such as `/list`. A button cannot repeat the words after the command, so
    /// with any it would do something else.
    private func incomplete(_ command: ParsedCommand) -> BotReply {
        // Their names until 0.13.0.
        if let client = ["list_machines": "list_clients", "remove_machine": "remove_client"][command.name] { return BotReply(text: "For the Macs in this chat, send /\(client).") }
        if command.name == "read" || command.name.hasPrefix("read_") {
            let report = command.name == "read" ? command.arguments.first ?? "" : String(command.name.dropFirst(5))
            let names = Command.all.filter { $0.verb == "get" }.map(\.telegramName).filter { name in BotCommand.all.contains { $0.name == name } }
            return BotReply(text: names.contains(report) ? "This command is now /\(report)." : "The reports have shorter names now: " + names.map { "/" + $0 }.joined(separator: ", "))
        }
        if let terminal = command.inTerminal { return BotReply(text: "This works only in a terminal on the Mac: herd \(terminal.name)") }
        let matches = BotCommand.all.filter { ParsedCommand(command: $0.name, []).inTerminal?.verb == command.name }
        guard !matches.isEmpty else { return BotReply(text: "Unknown command. Send /help for available commands.") }
        return BotReply(text: "/\(command.name) is not a full command. These are:\n" + matches.map { "/\($0.name) — \($0.description)" }.joined(separator: "\n"),
                        buttons: !command.arguments.isEmpty ? [] : matches.map { [.init(text: $0.name.replacingOccurrences(of: "_", with: " "), data: "/" + $0.name)] })
    }
    private func run(_ command: ParsedCommand, ack: (String) async throws -> Void) async throws -> String {
        switch command.name {
        case "run_update":
            try command.validateArity(0...0)
            if Updater.running(paths) { return "An update is already running. /update_log shows progress." }
            _ = try runner.output("launchctl", ["kickstart", "gui/\(getuid())/\(Paths.label).update"])
            return "Update requested. See /update_log for progress."
        case "list_outdated":
            try command.validateArity(0...0)
            if Updater.running(paths) { return "An update is running. Use /update_log." }
            try await ack("Checking for available updates…")
            _ = try? runner.output("brew", ["update", "--quiet"], timeout: 120)
            var result = ["Available updates"]
            for (title, tool, args, timeout) in [("Homebrew", "brew", ["outdated", "--verbose"], 120.0), ("mise", "mise", ["outdated", "--no-header"], 120.0),
                                                ("Rust", "rustup", ["check"], 60.0), ("macOS", "softwareupdate", ["--list"], 180.0)] {
                do {
                    let response = try runner.run(Invocation(executable: tool, arguments: args, timeout: timeout))
                    let body: String
                    if tool == "rustup" && !response.output.isEmpty {
                        body = response.output.components(separatedBy: "\n").filter { $0.lowercased().contains("update available") }.joined(separator: "\n")
                    } else { body = response.succeeded ? response.output : "Check failed (exit \(response.status))" }
                    result.append("\(title): \(body.isEmpty ? "up to date" : body)")
                } catch { result.append("\(title): check unavailable") }
            }
            return result.joined(separator: "\n") + "\n/run_update installs the configured tools. Install macOS updates manually."
        default: try command.validateArity(0...0); return try updateLog()
        }
    }
    func network() -> ReportBlock {
        guard let output = try? runner.output("ifconfig", ["-a"]) else { return .paragraph("Unavailable") }
        var interface = "", addresses: [[String]] = []
        for line in output.components(separatedBy: "\n") {
            if let name = capture(#"^([A-Za-z0-9]+):"#, in: line) { interface = name }
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2, ["inet", "inet6"].contains(parts[0]), interface != "lo0",
               !parts[1].hasPrefix("fe80:"), parts[1] != "::1", parts[1] != "127.0.0.1",
               !line.contains("temporary"), !line.contains("deprecated") { addresses.append([interface, String(parts[1])]) }
        }
        return addresses.isEmpty ? .paragraph("No allocated non-loopback addresses") : .table([["Interface", "Address"]] + addresses)
    }
    func updateLog() throws -> String {
        guard FileManager.default.fileExists(atPath: paths.database.path),
              let row = try Database(paths.database, readOnly: true).query("SELECT * FROM update_runs ORDER BY id DESC LIMIT 1").first else { return "No update runs recorded yet." }
        let status = row["status"]?.string == "RUNNING" && !Updater.running(paths) ? "INTERRUPTED" : row["status"]?.string ?? "Unknown"
        var body = ""
        if let path = row["log_path"]?.string {
            // Only attach/read logs owned by this installation.
            let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
            if file.path.hasPrefix(paths.data.appendingPathComponent("update-logs").resolvingSymlinksInPath().path + "/") {
                let text = UpdateSummary.clean(readText(file))
                let summary = UpdateSummary(text)
                body = status == "RUNNING" || summary.text.isEmpty ? text.components(separatedBy: "\n").filter { !$0.hasPrefix("DEBUG ") }.suffix(25).map { String($0.prefix(150)) }.joined(separator: "\n") : summary.text
            }
        }
        return Self.updateHeader(row, status: status) + "\n\(body)"
    }
    /// Header of /update_log: status (marking dry runs), start time and step
    /// counts. Failed steps are listed only when there are any.
    static func updateHeader(_ row: [String: SQLValue], status: String) -> String {
        let dryRun = row["dry_run"]?.double == 1 ? " (dry run)" : ""
        var text = ""
        if case .text(let value)? = row["failed_steps"] { text = value }
        let failed = text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var lines = ["Update — \(status)\(dryRun)", row["started_at"]?.string ?? ""]
        if let count = row["ok_steps"]?.double {
            lines.append("Steps: \(Int(count)) OK, " + (failed.isEmpty ? "none failed" : "\(failed.count) failed: \(failed.joined(separator: ", "))"))
        } else if !failed.isEmpty {
            lines.append("Failed: \(failed.joined(separator: ", "))")
        }
        return lines.joined(separator: "\n")
    }
}

struct BotUpdate: Decodable {
    struct Message: Decodable {
        struct Chat: Decodable { let id: Int64 }
        let chat: Chat
        let text: String?
        var date: Double? = nil
        var message_thread_id: Int64? = nil
        /// Set by `LinkClient` when the command was sent to all Macs: the reply goes to the main chat, with this name.
        var answerAs: String? = nil
    }
    /// A tapped inline button. `message` is the bot message carrying it.
    struct CallbackQuery: Decodable {
        let id: String
        let message: Message?
        let data: String?
    }
    let update_id: Int64
    let message: Message?
    let callback_query: CallbackQuery?
}
protocol BotTransport: Messaging {
    var chatID: String { get }
    func poll(offset: Int64) async throws -> [BotUpdate]
    func configure() async throws
    func typing() async throws
    /// Stops the tapped button's loading indicator.
    func answer(callback id: String) async throws
    /// The same chat, in one Mac's topic.
    func inTopic(_ id: Int64) -> BotTransport
    /// The main chat, where each message names the Mac.
    func inMainChat(naming machine: String) -> BotTransport
}
extension BotTransport {
    func inTopic(_ id: Int64) -> BotTransport { self }
    func inMainChat(naming machine: String) -> BotTransport { self }
}
extension Telegram: BotTransport {
    var chatID: String { credentials.chatID }
    func poll(offset: Int64) async throws -> [BotUpdate] {
        let response = try await request("getUpdates", fields: ["offset": offset, "timeout": 10, "allowed_updates": ["message", "callback_query"]], timeout: 15)
        guard let result = response["result"] else { throw VitalsError("Telegram response lacks updates") }
        return try JSONDecoder().decode([BotUpdate].self, from: JSONSerialization.data(withJSONObject: result))
    }
    func configure() async throws {
        _ = try await request("setMyCommands", fields: ["commands": BotCommand.all.map { ["command": $0.name, "description": ($0.arguments.isEmpty ? "" : $0.arguments + " — ") + $0.description] }])
    }
    func typing() async throws { try await deliver("sendChatAction", ["action": "typing"], timeout: 5) }
    func send(_ reply: BotReply) async throws { try await send(reply, silent: false) }
    func send(_ reply: BotReply, silent: Bool) async throws {
        let keyboard = reply.buttons.map { row in row.map { ["text": $0.text, "callback_data": $0.data] } }
        let markup: [String: Any] = keyboard.isEmpty ? [:] : ["reply_markup": ["inline_keyboard": keyboard]]
        if !reply.blocks.isEmpty && reply.text.utf16.count <= 4000 {
            let html = reply.blocks.map(\.html).joined(separator: "\n\n")
            do {
                try await deliver("sendMessage", ["text": html, "parse_mode": "HTML"].merging(markup) { $1 }, silent: silent)
                return
            } catch let error as Rejection where [400, 404].contains(error.status) {} // sent as plain text below
        }
        guard !markup.isEmpty else { return try await send(reply.text, silent: silent) }
        try await deliver("sendMessage", ["text": String(reply.text.prefix(3800))].merging(markup) { $1 }, silent: silent)
    }
    func answer(callback id: String) async throws { _ = try await request("answerCallbackQuery", fields: ["callback_query_id": id], timeout: 5) }
    /// Turns topics on when the first other Mac joins, and lists them in a sidebar so they can be found.
    func createTopic(_ name: String) async throws -> Int64 {
        let bot = try await request("getMe", fields: [:], timeout: 10)["result"] as? [String: Any]
        if bot?["has_topics_enabled"] as? Bool != true || bot?["has_topic_sidebar"] as? Bool != true {
            _ = try await request("setMySettings", fields: ["has_topics_enabled": true, "has_topic_sidebar": true, "allows_users_to_create_topics": false])
        }
        let topic = try await request("createForumTopic", fields: ["chat_id": chatID, "name": String(name.prefix(128))])["result"] as? [String: Any]
        guard let id = topic?["message_thread_id"] as? Int64 else { throw VitalsError("Telegram returned no topic") }
        return id
    }
    func inTopic(_ id: Int64) -> BotTransport { copy(inTopic: id) }
    func copy(inTopic id: Int64) -> Telegram {
        let copy = Telegram(credentials, session: session)
        copy.topic = { id }; copy.topicLost = topicLost
        return copy
    }
    func inMainChat(naming machine: String) -> BotTransport {
        let copy = Telegram(credentials, session: session)
        copy.machine = machine
        return copy
    }
}

actor BotLoop {
    private var transport: BotTransport
    let reload: (() async throws -> BotTransport)?
    let offsetFile: URL
    var offset: Int64
    private var connected = false
    private var conflictStart: Date?
    private var reportedConflict = false
    let handler: (ParsedCommand, Messaging) async throws -> BotReply
    let power: PowerEvents?
    let stopping: () -> Bool
    /// An older command could surprise the user, such as last night's update.
    static let commandLifetime: TimeInterval = 3600
    /// On the gateway: chooses the Macs that run a command.
    let route: ((_ text: String, _ topic: Int64?, _ update: Int64, _ received: Date) throws -> Routing)?
    /// Messages that jobs saved while they could not read the token.
    let outbox: Outbox?
    /// Where this Mac's own messages go.
    let home: (BotTransport) -> BotTransport
    let now: () -> Date
    private let pollFile: URL
    private var lastPoll: Date?
    init(transport: BotTransport, offsetFile: URL, power: PowerEvents? = nil,
         stopping: @escaping () -> Bool = { mv_cancelled() != 0 },
         reload: (() async throws -> BotTransport)? = nil,
         route: ((_ text: String, _ topic: Int64?, _ update: Int64, _ received: Date) throws -> Routing)? = nil,
         home: @escaping (BotTransport) -> BotTransport = { $0 }, outbox: Outbox? = nil,
         now: @escaping () -> Date = Date.init,
         handler: @escaping (ParsedCommand, Messaging) async throws -> BotReply) throws {
        self.reload = reload; self.route = route; self.home = home; self.outbox = outbox; self.now = now
        self.transport = transport; self.offsetFile = offsetFile; self.power = power; self.stopping = stopping; self.handler = handler
        let text = readText(offsetFile).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.isEmpty || Int64(text) != nil else { throw VitalsError("Invalid bot_offset") }
        offset = Int64(text) ?? 0
        let poll = offsetFile.deletingLastPathComponent().appendingPathComponent("last_poll")
        pollFile = poll
        lastPoll = Double(readText(poll).trimmingCharacters(in: .whitespacesAndNewlines)).map(Date.init(timeIntervalSince1970:))
    }
    private func reloadIfRequested() async {
        guard let reload, mv_take_reload() != 0 else { return }
        do {
            transport = try await reload()
            log("Reloaded Telegram credentials.")
        } catch {
            log("Telegram credential reload failed. Kept the previous credentials. Check dotsecenv access and the bot token, then retry.", level: .ERR)
        }
    }
    func process(_ updates: [BotUpdate]) async throws {
        for update in updates.sorted(by: { $0.update_id < $1.update_id }) where update.update_id >= offset {
            // Unprocessed messages stay with Telegram for the next start.
            if stopping() { return }
            // A reload can arrive during a long poll or the previous command.
            await reloadIfRequested()
            var transport = self.transport
            var reply: BotReply?
            var text: String?, topic: Int64?
            var sent = now()
            if let message = update.message, String(message.chat.id) == transport.chatID, message.text?.hasPrefix("/") == true {
                text = message.text; topic = message.message_thread_id
                if let date = message.date { sent = Date(timeIntervalSince1970: date) }
            }
            // A tapped button runs its command line, with the same checks as a
            // typed command; buttons on messages in other chats are ignored.
            if let callback = update.callback_query, let message = callback.message, String(message.chat.id) == transport.chatID {
                try? await transport.answer(callback: callback.id)
                text = callback.data; topic = message.message_thread_id
                // Telegram does not say when a button was tapped.
                if let lastPoll, now().timeIntervalSince(lastPoll) > Self.commandLifetime { sent = lastPoll }
            }
            if let topic, route != nil { transport = transport.inTopic(topic) }
            if let name = update.message?.answerAs { transport = transport.inMainChat(naming: name) }
            let asked = transport
            var note: BotReply?
            if let text, now().timeIntervalSince(sent) > Self.commandLifetime {
                reply = BotReply(text: "⌛ Not run, because it is more than 1 hour old: \(text)")
            } else if let text {
                do {
                    let routing = try route?(text, topic, update.update_id, sent) ?? Routing(text: text)
                    note = routing.reply
                    switch routing.place {
                    case .here: break
                    case .mainChat(let name): transport = transport.inMainChat(naming: name)
                    case .ownTopic: transport = home(transport)
                    }
                    if let text = routing.text {
                        try? await transport.typing()
                        reply = try await handler(ParsedCommand(text), transport)
                    }
                } catch { reply = BotReply(text: "Command failed: \(error)") }
            }
            // Record completion before sending a reply: a delivery failure must
            // not replay an update or start a second agent session.
            let next = update.update_id + 1
            try atomicWrite("\(next)\n", to: offsetFile)
            offset = next
            if let reply { try await transport.send(reply) }
            if let note { try await asked.send(note) }
        }
    }
    /// The updater waits for this before it accepts a new version.
    private func recordConnection() throws {
        guard !connected else { return }
        try atomicWrite("\(ProcessInfo.processInfo.processIdentifier) \(Application.version)\n",
                        to: offsetFile.deletingLastPathComponent().appendingPathComponent("bot_ready"))
        connected = true
    }
    /// Says once that something else reads this bot. A restart causes a short conflict with the bot's own last poll.
    private func reportConflict() async {
        let start = conflictStart ?? now()
        conflictStart = start
        guard !reportedConflict, now().timeIntervalSince(start) >= 60 else { return }
        do {
            try await transport.send("\(power?.machineName ?? "This Mac") may miss commands: another Mac or program reads the same bot. Only one may. If it is a Mac, set telegram.role to gateway on one Mac and to client on the others, then run herd install on each.")
            reportedConflict = true
        } catch { log("Cannot report the Telegram conflict", error: error) }
    }
    func poll() async throws {
        // A revoked token can prevent the next batch from ever arriving.
        await reloadIfRequested()
        await power?.announceStart(home(transport))
        let updates: [BotUpdate]
        do { updates = try await transport.poll(offset: offset) } catch let error as Telegram.Rejection where error.status == 409 {
            // Telegram accepted the token, and an older version would meet the same conflict.
            try recordConnection()
            await reportConflict()
            throw error
        }
        conflictStart = nil
        try recordConnection()
        try await process(updates)
        let time = now()
        if lastPoll.map({ time.timeIntervalSince($0) >= 60 }) ?? true {
            try atomicWrite("\(Int64(time.timeIntervalSince1970))\n", to: pollFile)
            lastPoll = time
        }
    }
    func sendSaved() async throws { try await outbox?.flush(now: now()) { try await self.home(self.transport).send($0) } }
    func run() async throws {
        let lock = try JobLock(offsetFile.deletingLastPathComponent().appendingPathComponent("bot.lock"))
        defer { withExtendedLifetime(lock) {} }
        let persisted = readText(offsetFile).trimmingCharacters(in: .whitespacesAndNewlines)
        guard persisted.isEmpty || Int64(persisted) != nil else { throw VitalsError("Invalid bot_offset") }
        offset = Int64(persisted) ?? 0
        do { try await transport.configure() } catch { log("Could not configure Telegram command menu", error: error) }
        // A poll can outlast the time launchd allows at shutdown, so the
        // farewell does not wait for it.
        let farewell = Task { [power] in
            while mv_cancelled() == 0 { try await Task.sleep(nanoseconds: 250_000_000) }
            await power?.announceStop(self.home(self.transport))
        }
        defer { farewell.cancel() }
        let saved = Task {
            var failed = false
            while !Task.isCancelled && mv_cancelled() == 0 {
                do { try await sendSaved(); failed = false }
                catch { if !failed { log("Cannot send the saved messages", error: error) }; failed = true }
                try await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
        defer { saved.cancel() }
        while mv_cancelled() == 0 && !Task.isCancelled {
            // A quiet bot logs nothing for days, and a crash must still reach the current log.
            if JobLog.current != nil { LogRotation.standard?.follow() }
            do { try await poll() }
            catch {
                if mv_cancelled() != 0 { break }
                log("Bot request failed", error: error)
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        if mv_cancelled() != 0 { _ = try? await farewell.value }
    }
}
