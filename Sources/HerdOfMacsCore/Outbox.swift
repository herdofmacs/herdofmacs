import Foundation

/// Messages that a job could not send because the GPG key is locked. The running bot, which still has the token, sends them.
struct Outbox {
    let paths: Paths
    static let limit = 50, lifetime: TimeInterval = 86400, lateAfter: TimeInterval = 300

    /// Replaces the last message when both have the same `kind`, so that repeats do not pile up.
    func save(_ reply: BotReply, kind: String? = nil, now: Date = Date()) throws {
        let database = try Database(paths.database), text = String(decoding: try JSONEncoder().encode(reply), as: UTF8.self)
        if let kind { try database.query("DELETE FROM outbox WHERE kind = ? AND id = (SELECT MAX(id) FROM outbox)", [.text(kind)]) }
        try database.query("INSERT INTO outbox (created, kind, message) VALUES (?,?,?)", [.number(now.timeIntervalSince1970), kind.map(SQLValue.text) ?? .null, .text(text)])
        try database.query("DELETE FROM outbox WHERE id NOT IN (SELECT id FROM outbox ORDER BY id DESC LIMIT \(Self.limit))")
    }
    /// Sends the oldest first, and deletes each one only after it was sent.
    func flush(now: Date = Date(), _ send: (BotReply) async throws -> Void) async throws {
        // The bot and a job can both try.
        guard let lock = try? JobLock(paths.data.appendingPathComponent("outbox.lock")) else { return }
        defer { withExtendedLifetime(lock) {} }
        for (id, reply) in try pending(now: now) {
            try await send(reply)
            try delete(upTo: id)
        }
    }
    /// The oldest first. A late one says when it was written.
    func pending(now: Date = Date()) throws -> [(id: Int64, reply: BotReply)] {
        let database = try Database(paths.database)
        try database.query("DELETE FROM outbox WHERE created < ?", [.number(now.timeIntervalSince1970 - Self.lifetime)])
        return try database.query("SELECT id, created, message FROM outbox ORDER BY id").compactMap { row in
            guard let id = row["id"]?.double, let text = row["message"]?.string,
                  var reply = try? JSONDecoder().decode(BotReply.self, from: Data(text.utf8)) else { return nil }
            let created = Date(timeIntervalSince1970: row["created"]?.double ?? 0)
            if now.timeIntervalSince(created) > Self.lateAfter {
                let note = ReportBlock.formatted([.italic("Late: this is from \(stamp(created)), when the GPG key was locked.")])
                reply = BotReply(blocks: [note] + (reply.blocks.isEmpty ? [.paragraph(reply.text)] : reply.blocks))
            }
            return (Int64(id), reply)
        }
    }
    func delete(upTo id: Int64) throws { try Database(paths.database).query("DELETE FROM outbox WHERE id <= ?", [.number(Double(id))]) }
}

struct OutboxMessenger: Messaging {
    let outbox: Outbox
    func send(_ text: String) async throws { try await send(BotReply(text: text)) }
    func send(_ reply: BotReply) async throws { try save(reply) }
    func save(_ reply: BotReply, kind: String? = nil) throws {
        try outbox.save(reply, kind: kind)
        log("Saved a Telegram message until the GPG key is unlocked. To unlock it, run \(Credentials.unlockCommand) in a terminal", level: .WARN)
    }
    func document(_ file: URL, caption: String) async throws { log("Not sent, because the GPG key is locked: \(file.path)", level: .WARN) }
}
