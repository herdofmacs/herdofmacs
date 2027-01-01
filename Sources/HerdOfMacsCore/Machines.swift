import Foundation

/// This Mac's topic, which the gateway creates. Every job reads it.
struct TopicFile {
    let url: URL
    init(_ paths: Paths) { url = paths.data.appendingPathComponent("telegram_topic") }
    private var words: [Substring] { readText(url).split(whereSeparator: \.isWhitespace) }
    var current: Int64? { words.count == 1 ? Int64(words[0]) : nil }
    var lost: Int64? { words.first == "lost" ? words.last.flatMap { Int64($0) } : nil }
    func save(_ topic: Int64) throws { try atomicWrite("\(topic)\n", to: url) }
    func lose(_ topic: Int64) { try? atomicWrite("lost \(topic)\n", to: url) }
    /// The gateway owns the main chat, so it needs no name there.
    func attach(to telegram: Telegram, machine: String? = nil) {
        telegram.machine = machine
        telegram.topic = { current }
        telegram.topicLost = { lose($0) }
    }
}

/// What the gateway does with a command from the chat.
struct Routing {
    enum Place: Equatable { case here, mainChat(_ name: String), ownTopic }
    /// The command to run on this Mac, if any, and where its reply goes.
    var text: String?, place = Place.here
    /// Sent where the command was sent.
    var reply: BotReply?
}

/// The gateway's record of the other Macs and of the commands waiting for them.
final class Machines {
    enum State: String { case asking, waiting, allowed, refused }
    struct Machine: Equatable {
        let id: String, name: String, state: State, topic: Int64?
        let lastSeen: Double, connectedSince: Double, announced: String
        /// nil for a Mac from before clients sent it.
        let version: String?
    }
    struct Command: Equatable { let id: Int64, machine: String, text: String, received: Double, mainChat: Bool }
    /// The last two are only in buttons, and keep their names: the question to join is asked once, maybe by the previous version.
    static let commands: Set<String> = ["list_clients", "remove_client", "allow_machine", "refuse_machine"]
    /// In the main chat, these ask for a Mac.
    static let targeted: Set<String> = ["run_update", "list_sessions", "kill_session", "new_session"]
    /// In the main chat, every connected Mac answers these.
    static let everywhere = Set(BotCommand.all.map(\.name)).subtracting(targeted).subtracting(commands).subtracting(["help"])
    /// The gateway in a button's data, where the other Macs have their Tailscale ID.
    private static let gatewayID = "here"
    static let idleAfter: TimeInterval = 600, contactLimit: TimeInterval = 90, steadyAfter: TimeInterval = 120
    let database: Database
    init(_ database: Database) { self.database = database }

    func all() throws -> [Machine] {
        try database.query("SELECT * FROM machines ORDER BY name, id").compactMap { row in
            guard let id = row["id"]?.string, let name = row["name"]?.string, let state = row["state"].flatMap({ State(rawValue: $0.string) }) else { return nil }
            return Machine(id: id, name: name, state: state, topic: row["topic"]?.double.map { Int64($0) }, lastSeen: row["last_seen"]?.double ?? 0,
                           connectedSince: row["connected_since"]?.double ?? 0, announced: row["announced"]?.string ?? "", version: row["version"].flatMap { if case .text(let version) = $0 { return version }; return nil })
        }
    }
    func machine(_ id: String) throws -> Machine? { try all().first { $0.id == id } }
    /// Records contact, and adds an unknown Mac that then asks to join.
    func contact(_ id: String, name: String, version: String? = nil, now: Double) throws {
        try database.query("""
            INSERT INTO machines (id, name, state, first_seen, last_seen, connected_since, announced, version) VALUES (?,?,'asking',?,?,?,'',?)
            ON CONFLICT(id) DO UPDATE SET name = excluded.name, version = excluded.version,
            connected_since = CASE WHEN excluded.last_seen - last_seen > ? THEN excluded.last_seen ELSE connected_since END, last_seen = excluded.last_seen
            """, [.text(id), .text(name), .number(now), .number(now), .number(now), version.map { .text($0) } ?? .null, .number(Self.contactLimit)])
    }
    func set(_ id: String, state: State) throws { try database.query("UPDATE machines SET state = ? WHERE id = ?", [.text(state.rawValue), .text(id)]) }
    func set(_ id: String, topic: Int64?) throws {
        try database.query("UPDATE machines SET topic = ? WHERE id = ?", [topic.map { .number(Double($0)) } ?? .null, .text(id)])
    }
    func set(_ id: String, announced: String) throws { try database.query("UPDATE machines SET announced = ? WHERE id = ?", [.text(announced), .text(id)]) }
    func forget(topic: Int64) throws { try database.query("UPDATE machines SET topic = NULL WHERE topic = ?", [.number(Double(topic))]) }
    func remove(_ id: String) throws {
        try database.query("DELETE FROM machine_commands WHERE machine = ?", [.text(id)])
        try database.query("DELETE FROM machines WHERE id = ?", [.text(id)])
    }

    /// IDs follow the clock, so they keep rising even if this database is lost.
    func enqueue(_ text: String, for machine: String, update: Int64, received: Double, now: Double, mainChat: Bool = false) throws {
        try database.query("""
            INSERT OR IGNORE INTO machine_commands (id, update_id, machine, text, received, main_chat)
            VALUES (max(?, (SELECT coalesce(max(id), 0) + 1 FROM machine_commands)), ?, ?, ?, ?, ?)
            """, [.number((now * 1000).rounded(.down)), .number(Double(update)), .text(machine), .text(text), .number(received), .number(mainChat ? 1 : 0)])
    }
    private func command(_ row: [String: SQLValue]) -> Command {
        Command(id: Int64(row["id"]?.double ?? 0), machine: row["machine"]?.string ?? "", text: row["text"]?.string ?? "", received: row["received"]?.double ?? 0,
                mainChat: row["main_chat"]?.double == 1)
    }
    func waiting(for machine: String, after id: Int64, now: Double) throws -> [Command] {
        try database.query("SELECT * FROM machine_commands WHERE machine = ? AND id > ? AND received >= ? ORDER BY id",
                           [.text(machine), .number(Double(id)), .number(now - BotLoop.commandLifetime)]).map(command)
    }
    func finished(_ machine: String, upTo id: Int64) throws {
        try database.query("DELETE FROM machine_commands WHERE machine = ? AND id <= ?", [.text(machine), .number(Double(id))])
    }
    func expired(_ now: Double) throws -> [Command] {
        try database.query("SELECT * FROM machine_commands WHERE received < ? ORDER BY id", [.number(now - BotLoop.commandLifetime)]).map(command)
    }
    func drop(_ command: Command) throws { try database.query("DELETE FROM machine_commands WHERE id = ?", [.number(Double(command.id))]) }

    /// A topic belongs to one Mac. The main chat is for all of them, or asks which one.
    /// `own` and `name` are this Mac's topic and name.
    func route(_ text: String, topic: Int64?, own: Int64?, name: String, update: Int64, received: Date, now: Date = Date()) throws -> Routing {
        if let topic, topic == own { return Routing(text: text) }
        let macs = try all().filter { $0.state == .allowed }, time = now.timeIntervalSince1970
        func isOffline(_ machine: Machine) -> Bool { time - machine.lastSeen > Self.contactLimit }
        func pass(_ text: String, to machine: Machine) throws -> BotReply? {
            try enqueue(text, for: machine.id, update: update, received: received.timeIntervalSince1970, now: time)
            guard isOffline(machine) else { return nil }
            let end = received.timeIntervalSince1970 + BotLoop.commandLifetime
            return BotReply(naming: machine.name, "\(machine.name) is offline. It runs this if it is back by \(Outage.clock(end)).")
        }
        func sent(to name: String) -> BotReply { BotReply(naming: name, "Sent to \(name). The answer appears in its topic.") }
        if let topic {
            guard let machine = macs.first(where: { $0.topic == topic }) else {
                return Routing(reply: BotReply(text: "No Mac uses this topic. Send the command in the main chat or in another Mac's topic."))
            }
            return Routing(reply: try pass(text, to: machine))
        }
        let command = ParsedCommand(text)
        // A button from the question below.
        if command.name == "on" {
            let words = text.split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
            guard words.count == 3, words[2].hasPrefix("/") else { throw VitalsError("Send a command, then choose a Mac with the buttons") }
            if words[1] == Self.gatewayID { return Routing(text: words[2], place: .ownTopic, reply: sent(to: name)) }
            guard let machine = macs.first(where: { $0.id == words[1] }) else { throw VitalsError("That Mac is no longer in the list") }
            return Routing(reply: try pass(words[2], to: machine) ?? sent(to: machine.name))
        }
        guard !macs.isEmpty else { return Routing(text: text) }
        if Self.targeted.contains(command.name) {
            let buttons = ([(Self.gatewayID, name)] + macs.map { ($0.id, (isOffline($0) ? "💤 " : "") + $0.name) })
                .map { [BotReply.Button(text: $0.1, data: "/on \($0.0) \(text)")] }
            guard buttons.allSatisfy({ $0[0].data.utf8.count <= BotReply.maxButtonData }) else {
                return Routing(reply: BotReply(text: "This is too long for a button. Send it in the topic of the Mac that should run it."))
            }
            return Routing(reply: BotReply(text: "On which Mac? \(text)", buttons: buttons))
        }
        guard Self.everywhere.contains(command.name) else { return Routing(text: text) }
        for (index, machine) in macs.enumerated() where !isOffline(machine) {
            // One update becomes several commands. Telegram's own IDs are positive, so these never match one.
            try enqueue(text, for: machine.id, update: -(update * 1024 + Int64(index)), received: received.timeIntervalSince1970, now: time, mainChat: true)
        }
        let offline = macs.filter(isOffline).map { "💤 \($0.name) is offline, last seen \(stamp(Date(timeIntervalSince1970: $0.lastSeen)).prefix(16))" }
        return Routing(text: text, place: .mainChat(name), reply: offline.isEmpty ? nil : BotReply(text: offline.joined(separator: "\n")))
    }
    private func status(_ machine: Machine, now: Double) -> (icon: String, text: String) {
        switch machine.state {
        case .asking, .waiting: return ("❔", "waiting for you to allow it")
        case .refused: return ("⛔️", "refused")
        case .allowed:
            let age = now - machine.lastSeen
            if age <= Self.contactLimit { return ("🟢", "connected") }
            let seen = "last seen \(String(stamp(Date(timeIntervalSince1970: machine.lastSeen)).prefix(16)))"
            if machine.announced == "locked" { return ("🔒", "GPG key locked, \(seen)") }
            return age <= Self.idleAfter ? ("🟡", seen) : ("💤", "idle, \(seen)")
        }
    }
    func list(gateway: String, version: String, now: Double) throws -> ReportBlock {
        let rows = [("🟢", gateway, "\(version) · gateway")] + (try all()).map { machine in
            let (icon, state) = status(machine, now: now)
            return (icon, machine.name, "\(machine.version ?? "version unknown") · \(state)")
        }
        return .formatted(rows.enumerated().flatMap { index, row -> [ReportBlock.Span] in
            [.text((index == 0 ? "" : "\n") + row.0 + " "), .bold(row.1), .text(" · " + row.2)]
        })
    }
}

extension CommandDispatcher {
    func machinesReply(_ command: ParsedCommand, now: Date = Date()) throws -> BotReply {
        guard settings.telegramRole == .gateway else {
            return BotReply(text: settings.telegramRole == .client ? "Send this in the main chat: the gateway keeps the list."
                : "This Mac works alone. To add others, set telegram.role to gateway in config.yaml and restart the bot.")
        }
        let reads = command.name == "list_clients" || command.arguments.isEmpty
        // The bot creates the database at its start.
        guard FileManager.default.fileExists(atPath: paths.database.path) else { return BotReply(text: "No other Macs.") }
        let machines = Machines(try Database(paths.database, readOnly: reads))
        if command.name == "list_clients" {
            try command.validateArity(0...0)
            return BotReply(blocks: [try machines.list(gateway: settings.machineName, version: Application.release, now: now.timeIntervalSince1970)])
        }
        if command.name == "remove_client" && command.arguments.isEmpty {
            let all = try machines.all(), hosts = Tailnet(runner: runner).hosts()
            let buttons = all.map { machine -> [BotReply.Button] in
                guard let known = hosts[machine.id] else { return [.init(text: machine.name, data: "/remove_client \(machine.id)")] }
                let data = "/remove_client \(known.host)"
                if all.filter({ hosts[$0.id]?.host == known.host }).count == 1, data.utf8.count <= BotReply.maxButtonData {
                    return [.init(text: known.host, data: data)]
                }
                // Tailscale keeps the names apart, so this is for a list it no longer matches.
                return [.init(text: "\(known.host) \(known.address)", data: "/remove_client \(machine.id)")]
            }
            return buttons.isEmpty ? BotReply(text: "No other Macs.") : BotReply(text: "Remove which Mac? It then gets no commands.", buttons: buttons)
        }
        try command.validateArity(1...1)
        var found = try machines.machine(command.arguments[0])
        if found == nil {
            // A Tailscale name, when exactly one Mac in the list has it.
            let hosts = Tailnet(runner: runner).hosts()
            let named = try machines.all().filter { hosts[$0.id]?.host == command.arguments[0].lowercased() }
            guard named.count <= 1 else { throw VitalsError("\(named.count) Macs are named \(command.arguments[0]). Run herd remove client for their IDs.") }
            found = named.first
        }
        guard let machine = found else { throw VitalsError("That Mac is no longer in the list") }
        switch command.name {
        case "allow_machine":
            guard machine.state != .allowed else { return BotReply(naming: machine.name, "\(machine.name) is already allowed.") }
            try machines.set(machine.id, state: .allowed)
            return BotReply(naming: machine.name, "\(machine.name) is allowed. Its topic appears when it connects.")
        case "refuse_machine":
            try machines.set(machine.id, state: .refused)
            return BotReply(naming: machine.name, "\(machine.name) is refused. To let it ask again, use /remove_client.")
        default:
            // A removed Mac may only ask again; it receives nothing until it is allowed.
            try machines.remove(machine.id)
            return BotReply(naming: machine.name, "Removed \(machine.name). If it still runs herd, it asks to join again.")
        }
    }
}
