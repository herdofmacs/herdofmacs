import Foundation

/// `herd get logs`: the shared log and its older files, newest line first.
struct LogReader {
    var path = JobLog.file
    /// Newest first.
    var older: [URL] = LogRotation.standard?.older ?? []
    /// A field's value, printed as in the log but without quotes.
    enum Value: Decodable, CustomStringConvertible {
        case scalar(String), list([Value])
        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let flag = try? value.decode(Bool.self) { self = .scalar("\(flag)") }
            else if let whole = try? value.decode(Int.self) { self = .scalar("\(whole)") }
            else if let number = try? value.decode(Double.self) { self = .scalar("\(number)") }
            else if let text = try? value.decode(String.self) { self = .scalar(text) }
            else if let list = try? value.decode([Value].self) { self = .list(list) }
            else { self = .scalar("null") } // `log` writes no nested objects.
        }
        var description: String {
            switch self {
            case .scalar(let text): return text
            case .list(let values): return "[" + values.map(\.description).joined(separator: ", ") + "]"
            }
        }
    }
    private static func fields(_ line: Substring) -> [String: Value]? { try? JSONDecoder().decode([String: Value].self, from: Data(line.utf8)) }

    /// `level` also lets the worse ones through. Lines from before `since` are left out.
    func lines(level: LogLevel?, since: Date? = nil, limit: Int, pretty: Bool, paint: Application.Paint = { terminalColor($0, $1) }) throws -> [String] {
        // Right after a move, the log is missing until the next line.
        let files = (FileManager.default.fileExists(atPath: path) ? [URL(fileURLWithPath: path)] : []) + older
        guard !files.isEmpty else {
            throw VitalsError("There is no log yet: \(path). The background jobs write it. To start them, run herd install on this Mac.")
        }
        // shortcut: reads whole files, read them from the end when one outgrows memory.
        var found: [String] = []
        let start = since.map(JobLog.time)
        for file in files {
            let text = String(decoding: try Data(contentsOf: file), as: UTF8.self)
            for line in text.split(separator: "\n").reversed() {
                if found.count == limit { return found }
                let fields = Self.fields(line)
                // The text of a crash has no time. It is as new as the line before it in the list.
                if let start, let time = fields?["time"]?.description, time < start { return found }
                // Only a crash writes plain text to the log.
                let lineLevel = fields?["level"].flatMap { LogLevel(rawValue: $0.description) } ?? .ERR
                if let level, lineLevel.severity < level.severity { continue }
                found.append(pretty ? Self.pretty(fields ?? ["message": .scalar(String(line))], lineLevel, paint) : String(line))
            }
        }
        return found
    }
    /// The time, level, job and message, then `name=value` for each other field. The health check's issues and the error are below them.
    /// The level's color shows how serious a line is, so messages, values and errors have none.
    static func pretty(_ fields: [String: Value], _ level: LogLevel, _ paint: Application.Paint) -> String {
        // Text from another device must not control the terminal.
        func safe(_ text: String) -> String { String(String.UnicodeScalarView(text.unicodeScalars.filter { $0 == "\n" || $0.properties.generalCategory != .control })) }
        func indented(_ text: String) -> String { safe(text).replacingOccurrences(of: "\n", with: "\n    ") }
        func padded(_ text: String, _ width: Int) -> String { text + String(repeating: " ", count: max(0, width - text.count)) }
        let color: Int
        switch level { case .ERR: color = 31; case .WARN: color = 33; case .INFO: color = 32; case .DEBUG: color = 35 }
        var parts = [paint(padded(level.rawValue, 5), color)]
        if let time = fields["time"] { parts.insert(paint(safe("\(time)"), 90), at: 0) }
        if let job = fields["job"] { parts.append(paint(padded(safe("\(job)"), 11), 90)) }
        if let message = fields["message"] { parts.append(indented("\(message)")) }
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) where !["time", "level", "job", "message", "issues", "error"].contains(name) {
            parts.append(paint(safe(name), 36) + "=" + indented("\(value)"))
        }
        var below = [fields["issues"], fields["error"]].compactMap { $0 }
        if case .list(let issues)? = below.first { below.replaceSubrange(...0, with: issues) }
        return parts.joined(separator: " ") + below.map { "\n    " + indented("\($0)") }.joined()
    }
}
