import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

protocol Messaging {
    func send(_ text: String) async throws
    func send(_ reply: BotReply) async throws
    func document(_ file: URL, caption: String) async throws
}
extension Messaging {
    func send(_ reply: BotReply) async throws { try await send(reply.text) }
}
struct ConsoleMessenger: Messaging {
    var tag = "SKIP_TELEGRAM"
    func send(_ text: String) async throws { log("[\(tag)] \(text)") }
    func document(_ file: URL, caption: String) async throws { log("[\(tag)] attachment: \(file.path) (\(caption))") }
}

final class Telegram: Messaging {
    struct Rejection: Error, CustomStringConvertible {
        let status: Int
        var topicMissing = false
        var description: String { "Telegram rejected the request (HTTP \(status))" }
    }
    let credentials: Credentials
    let session: URLSession
    /// The topic that messages go to; nil is the main chat.
    var topic: () -> Int64? = { nil }
    var topicLost: (Int64) -> Void = { _ in }
    /// Named in messages to the main chat, which several Macs share.
    var machine: String?
    /// Where jobs send notifications: their log when Telegram is off, and the outbox while the GPG key is locked.
    static func notifier(_ paths: Paths, settings: Settings, process: SecretCapturing = SecretProcess()) throws -> Messaging {
        guard settings.telegramEnabled else { return ConsoleMessenger(tag: "Telegram is off") }
        let telegram: Telegram
        do { telegram = Telegram(try Credentials.load(paths, settings: settings, process: process)) }
        catch let failure as SecretFailure where failure.isLocked { return OutboxMessenger(outbox: Outbox(paths: paths)) }
        switch settings.telegramRole {
        case .client: TopicFile(paths).attach(to: telegram, machine: settings.machineName)
        case .gateway: TopicFile(paths).attach(to: telegram)
        default: break
        }
        return telegram
    }
    init(_ credentials: Credentials, session: URLSession = URLSession(configuration: .ephemeral)) { self.credentials = credentials; self.session = session }
    static func reloaded(_ paths: Paths, botID: String, session: URLSession,
                         process: SecretCapturing = SecretProcess()) async throws -> Telegram {
        let credentials = try Credentials.load(paths, settings: Settings.load(paths), process: process)
        // The saved offset and pending updates belong to one bot.
        guard credentials.botID == botID else { throw VitalsError("The token belongs to a different bot") }
        let candidate = Telegram(credentials, session: session)
        _ = try await candidate.request("getMe", fields: [:], timeout: 10)
        return candidate
    }
    // Telegram limits text to 4096 UTF-16 units. Keep headroom, split at lines,
    // and never split a Character (including emoji/combining sequences).
    static func chunks(_ text: String, limit: Int = 4000) -> [String] {
        var chunks: [String] = [], current = ""
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let addition = (index == 0 ? "" : "\n") + line
            if current.utf16.count + addition.utf16.count <= limit { current += addition; continue }
            if !current.isEmpty { chunks.append(current); current = "" }
            for char in addition {
                if current.utf16.count + String(char).utf16.count > limit && !current.isEmpty { chunks.append(current); current = "" }
                // A pathological grapheme can exceed the limit; split its Unicode scalars.
                if String(char).utf16.count > limit {
                    for scalar in char.unicodeScalars {
                        if current.utf16.count + String(scalar).utf16.count > limit { chunks.append(current); current = "" }
                        current += String(scalar)
                    }
                } else { current.append(char) }
            }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
    /// Sends to this Mac's topic, or to the main chat when the topic was deleted.
    func deliver(_ method: String, _ fields: [String: Any], silent: Bool = false, timeout: Double = 40) async throws {
        var fields = fields
        fields["chat_id"] = credentials.chatID
        if silent { fields["disable_notification"] = true }
        guard let topic = topic() else { _ = try await request(method, fields: inMainChat(fields), timeout: timeout); return }
        do { _ = try await request(method, fields: fields.merging(["message_thread_id": topic]) { $1 }, timeout: timeout) }
        catch let error as Rejection where error.topicMissing {
            topicLost(topic)
            _ = try await request(method, fields: inMainChat(fields), timeout: timeout)
        }
    }
    /// The main chat belongs to the gateway, which would run a tapped button itself.
    private func inMainChat(_ fields: [String: Any]) -> [String: Any] {
        guard let machine, let text = fields["text"] as? String else { return fields }
        var fields = fields
        let isHTML = fields.updateValue("HTML", forKey: "parse_mode") != nil
        let named = isHTML && text.contains(escape(machine)) ? text : isHTML ? "<b>\(escape(machine))</b>: \(text)" : Self.named(text, machine)
        fields["text"] = named
        if fields.removeValue(forKey: "reply_markup") != nil {
            fields["text"] = named + "\n\nThis Mac has no topic now. Send the command again in its new topic."
        }
        return fields
    }
    /// Plain text as HTML, with the Mac's name in bold and added when it is missing.
    private static func named(_ text: String, _ name: String) -> String {
        ReportBlock.naming(name, text.contains(name) ? text : "\(name): \(text)").html
    }
    func request(_ method: String, fields: [String: Any], timeout: Double = 40) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://api.telegram.org/bot\(credentials.token)/\(method)")!)
        request.httpMethod = "POST"; request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: fields)
        return try await perform(request)
    }
    private func perform(_ request: URLRequest) async throws -> [String: Any] {
        let data: Data; let response: URLResponse
        do { (data, response) = try await session.data(for: request) }
        catch { throw VitalsError("Telegram transport failed (\((error as NSError).code)); retry later") }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with: data) as? [String: Any], json["ok"] as? Bool == true else {
            // Do not print the URL/token, response body, or request headers.
            let reason = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["description"] as? String
            throw Rejection(status: (response as? HTTPURLResponse)?.statusCode ?? 0, topicMissing: reason?.contains("message thread not found") == true)
        }
        return json
    }
    func send(_ text: String) async throws { try await send(text, silent: false) }
    func send(_ text: String, silent: Bool) async throws {
        for chunk in Self.chunks(text) {
            // Plain text avoids Markdown rejection of dynamic names, logs and URLs.
            try await deliver("sendMessage", ["text": chunk], silent: silent)
        }
    }
    func document(_ file: URL, caption: String) async throws {
        let topic = topic()
        do { try await upload(file, caption: caption, topic: topic) }
        catch let error as Rejection where error.topicMissing {
            topic.map(topicLost)
            try await upload(file, caption: caption, topic: nil)
        }
    }
    private func upload(_ file: URL, caption: String, topic: Int64?) async throws {
        let name = topic == nil ? machine : nil, short = String(caption.prefix(900))
        let caption = name.map { Self.named(short, $0) } ?? short
        let boundary = "herd-" + UUID().uuidString
        var body = Data()
        func append(_ text: String) { body.append(Data(text.utf8)) }
        for (name, value) in [("chat_id", credentials.chatID), ("caption", caption)] + (name == nil ? [] : [("parse_mode", "HTML")]) + (topic.map { [("message_thread_id", "\($0)")] } ?? []) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n")
        }
        append("--\(boundary)\r\nContent-Disposition: form-data; name=\"document\"; filename=\"update.log\"\r\nContent-Type: text/plain\r\n\r\n")
        body.append(try Data(contentsOf: file)); append("\r\n--\(boundary)--\r\n")
        var request = URLRequest(url: URL(string: "https://api.telegram.org/bot\(credentials.token)/sendDocument")!)
        request.httpMethod = "POST"; request.timeoutInterval = 120; request.httpBody = body
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        _ = try await perform(request)
    }
}

enum ReportBlock: Equatable, Codable {
    enum Span: Equatable, Codable {
        /// Telegram copies `code` when it is tapped, and never turns a path in it into a command.
        case text(String), bold(String), italic(String), code(String)

        var plain: String {
            switch self {
            case .text(let text), .bold(let text), .italic(let text), .code(let text): return text
            }
        }

        var html: String {
            switch self {
            case .text(let text): return escape(text)
            case .bold(let text): return "<b>\(escape(text))</b>"
            case .italic(let text): return "<i>\(escape(text))</i>"
            case .code(let text): return "<code>\(escape(text))</code>"
            }
        }
    }

    case heading(String), paragraph(String), formatted([Span]), chart(String), table([[String]])

    /// Text about a Mac, with the first mention of its name in bold.
    static func naming(_ name: String, _ text: String) -> ReportBlock { marking(.bold(name), in: text) }
    /// Text with the first mention of a span's words shown as that span.
    static func marking(_ span: Span, in text: String) -> ReportBlock {
        guard let range = text.range(of: span.plain) else { return .paragraph(text) }
        return .formatted([.text(String(text[..<range.lowerBound])), span, .text(String(text[range.upperBound...]))])
    }

    var plain: String {
        switch self {
        case .heading(let text), .paragraph(let text), .chart(let text): return text
        case .formatted(let spans): return spans.map(\.plain).joined()
        case .table(let rows): return Self.align(rows)
        }
    }

    /// Telegram's HTML style. Every client can show it, unlike rich messages.
    var html: String {
        switch self {
        case .heading(let text): return Span.italic(text).html
        case .paragraph(let text): return escape(text)
        case .formatted(let spans): return spans.map(\.html).joined()
        case .chart(let text): return "<pre>\(escape(text))</pre>"
        case .table(let rows):
            // Phones wrap long lines, so turn a table sideways when that is narrower.
            let upright = Self.align(rows)
            let sideways = Self.align((rows.first ?? []).indices.map { column in rows.map { $0[column] } })
            return "<pre>\(escape(Self.width(sideways) < Self.width(upright) ? sideways : upright))</pre>"
        }
    }

    private static func width(_ text: String) -> Int { text.split(separator: "\n").map(\.count).max() ?? 0 }
    private static func align(_ rows: [[String]]) -> String {
        let widths = (rows.first ?? []).indices.map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { index, text in
                index == row.count - 1 ? text : text + String(repeating: " ", count: widths[index] - text.count)
            }.joined(separator: "  ")
        }.joined(separator: "\n")
    }
}

private func escape(_ text: String) -> String {
    text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
}
