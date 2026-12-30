import Foundation

/// The topic that the gateway gave this Mac. Every job reads it.
struct TopicFile {
    let url: URL
    init(_ paths: Paths) { url = paths.data.appendingPathComponent("telegram_topic") }
    private var words: [Substring] { readText(url).split(whereSeparator: \.isWhitespace) }
    var current: Int64? { words.count == 1 ? Int64(words[0]) : nil }
    var lost: Int64? { words.first == "lost" ? words.last.flatMap { Int64($0) } : nil }
    func save(_ topic: Int64) throws { try atomicWrite("\(topic)\n", to: url) }
    func attach(to telegram: Telegram, machine: String) {
        telegram.machine = machine
        telegram.topic = { current }
        telegram.topicLost = { try? atomicWrite("lost \($0)\n", to: url) }
    }
}

/// The gateway's record of the other Macs and of the commands waiting for them.
final class Machines {
    enum State: String { case asking, waiting, allowed, refused }
    struct Machine: Equatable {
        let id: String, name: String, state: State, topic: Int64?
        let lastSeen: Double, connectedSince: Double, announced: String
    }
    struct Command: Equatable { let id: Int64, machine: String, text: String, received: Double }
    static let commands: Set<String> = ["list_machines", "remove_machine", "allow_machine", "refuse_machine"]
    static let idleAfter: TimeInterval = 600, contactLimit: TimeInterval = 90, steadyAfter: TimeInterval = 120
    let database: Database
    init(_ database: Database) { self.database = database }

    func all() throws -> [Machine] {
        try database.query("SELECT * FROM machines ORDER BY name, id").compactMap { row in
            guard let id = row["id"]?.string, let name = row["name"]?.string, let state = row["state"].flatMap({ State(rawValue: $0.string) }) else { return nil }
            return Machine(id: id, name: name, state: state, topic: row["topic"]?.double.map { Int64($0) }, lastSeen: row["last_seen"]?.double ?? 0,
                           connectedSince: row["connected_since"]?.double ?? 0, announced: row["announced"]?.string ?? "")
        }
    }
    func machine(_ id: String) throws -> Machine? { try all().first { $0.id == id } }
    /// Records contact, and adds an unknown Mac that then asks to join.
    func contact(_ id: String, name: String, now: Double) throws {
        try database.query("""
            INSERT INTO machines (id, name, state, first_seen, last_seen, connected_since, announced) VALUES (?,?,'asking',?,?,?,'')
            ON CONFLICT(id) DO UPDATE SET name = excluded.name,
            connected_since = CASE WHEN excluded.last_seen - last_seen > ? THEN excluded.last_seen ELSE connected_since END, last_seen = excluded.last_seen
            """, [.text(id), .text(name), .number(now), .number(now), .number(now), .number(Self.contactLimit)])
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
    func enqueue(_ text: String, for machine: String, update: Int64, received: Double, now: Double) throws {
        try database.query("""
            INSERT OR IGNORE INTO machine_commands (id, update_id, machine, text, received)
            VALUES (max(?, (SELECT coalesce(max(id), 0) + 1 FROM machine_commands)), ?, ?, ?, ?)
            """, [.number((now * 1000).rounded(.down)), .number(Double(update)), .text(machine), .text(text), .number(received)])
    }
    private func command(_ row: [String: SQLValue]) -> Command {
        Command(id: Int64(row["id"]?.double ?? 0), machine: row["machine"]?.string ?? "", text: row["text"]?.string ?? "", received: row["received"]?.double ?? 0)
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

    /// A command from a topic. The reply explains why it does not run now, if so.
    func route(_ text: String, topic: Int64, update: Int64, received: Date, now: Date = Date()) throws -> BotReply? {
        guard let machine = try all().first(where: { $0.topic == topic && $0.state == .allowed }) else {
            return BotReply(text: "No Mac uses this topic. Send the command in the main chat or in another Mac's topic.")
        }
        let time = now.timeIntervalSince1970
        try enqueue(text, for: machine.id, update: update, received: received.timeIntervalSince1970, now: time)
        guard time - machine.lastSeen > Self.contactLimit else { return nil }
        let end = received.timeIntervalSince1970 + BotLoop.commandLifetime
        return BotReply(naming: machine.name, "\(machine.name) is offline. It runs this if it is back by \(Outage.clock(end)).")
    }
    func list(gateway: String, now: Double) throws -> ReportBlock {
        let rows = [("🟢", gateway, "gateway")] + (try all()).map { machine in
            switch machine.state {
            case .asking, .waiting: return ("❔", machine.name, "waiting for you to allow it")
            case .refused: return ("⛔️", machine.name, "refused")
            case .allowed:
                let age = now - machine.lastSeen
                if age <= Self.contactLimit { return ("🟢", machine.name, "connected") }
                let seen = "last seen \(String(stamp(Date(timeIntervalSince1970: machine.lastSeen)).prefix(16)))"
                return age <= Self.idleAfter ? ("🟡", machine.name, seen) : ("💤", machine.name, "idle, \(seen)")
            }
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
        let reads = command.name == "list_machines" || command.arguments.isEmpty
        // The bot creates the database at its start.
        guard FileManager.default.fileExists(atPath: paths.database.path) else { return BotReply(text: "No other Macs.") }
        let machines = Machines(try Database(paths.database, readOnly: reads))
        if command.name == "list_machines" {
            try command.validateArity(0...0)
            return BotReply(blocks: [try machines.list(gateway: settings.machineName, now: now.timeIntervalSince1970)])
        }
        if command.name == "remove_machine" && command.arguments.isEmpty {
            let buttons = try machines.all().map { [BotReply.Button(text: $0.name, data: "/remove_machine \($0.id)")] }
            return buttons.isEmpty ? BotReply(text: "No other Macs.") : BotReply(text: "Remove which Mac? It then gets no commands.", buttons: buttons)
        }
        try command.validateArity(1...1)
        guard let machine = try machines.machine(command.arguments[0]) else { throw VitalsError("That Mac is no longer in the list") }
        switch command.name {
        case "allow_machine":
            guard machine.state != .allowed else { return BotReply(naming: machine.name, "\(machine.name) is already allowed.") }
            try machines.set(machine.id, state: .allowed)
            return BotReply(naming: machine.name, "\(machine.name) is allowed. Its topic appears when it connects.")
        case "refuse_machine":
            try machines.set(machine.id, state: .refused)
            return BotReply(naming: machine.name, "\(machine.name) is refused. To let it ask again, use /remove_machine.")
        default:
            // A removed Mac may only ask again; it receives nothing until it is allowed.
            try machines.remove(machine.id)
            return BotReply(naming: machine.name, "Removed \(machine.name). If it still runs herd, it asks to join again.")
        }
    }
}
