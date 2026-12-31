import Foundation

/// Written to the log as spelled here.
enum LogLevel: String { case ERR, WARN, INFO, DEBUG }

/// The log that all background jobs share: one JSON object a line, with the time in UTC first, then the level.
package final class JobLog: @unchecked Sendable {
    package static let file = "/tmp/herdofmacs.jsonl"
    /// Holds the job's name. The launchd jobs and the menu bar app's update set it; in a terminal, messages stay text.
    package static let variable = "HERDOFMACS_LOG_JOB"
    static let current = ProcessInfo.processInfo.environment[variable].map(JobLog.init)
    /// A loop that retries every few seconds repeats its error. One line an hour is enough, with the number left out.
    static let repeatInterval: TimeInterval = 3600
    let job: String
    private let lock = NSLock()
    private var problems: [String: (logged: Date, skipped: Int)] = [:]
    init(job: String) { self.job = job }

    /// Nil when the same problem was logged less than an hour ago.
    func line(_ message: String, level: LogLevel, fields: [String: Any], now: Date = Date()) -> String? {
        var fields = fields
        // A failed answer to a request, such as a credential reload, has no error field and always counts.
        if fields["error"] != nil || level == .WARN {
            let key = "\(message)\n\(fields["error"] ?? "")"
            lock.lock(); defer { lock.unlock() }
            if let last = problems[key] {
                if now.timeIntervalSince(last.logged) < Self.repeatInterval { problems[key]?.skipped += 1; return nil }
                if last.skipped > 0 { fields["skipped_repeats"] = last.skipped }
            }
            problems[key] = (now, 0)
        }
        fields["job"] = job; fields["message"] = message
        let time = ISO8601DateFormatter.string(from: now, timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
        // JSONSerialization cannot put a key first, so these two are written by hand.
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return "{\"time\":\"\(time)\",\"level\":\"\(level.rawValue)\"," + String(decoding: data.dropFirst(), as: UTF8.self)
    }
    /// What the job `name` said last in `lines`.
    static func last(_ name: String, in lines: String) -> String? {
        lines.split(separator: "\n").reversed().lazy
            .compactMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
            .first { $0["job"] as? String == name }
            .flatMap { ($0["error"] ?? $0["message"]) as? String }
    }
}

/// One event: a JSON line in a job, "message: error" in a terminal. An error makes the level ERR.
func log(_ message: String, error: Error? = nil, level: LogLevel? = nil, _ fields: [String: Any] = [:]) {
    var fields = fields, text: String? = message
    if let error { fields["error"] = "\(error)"; text = "\(message): \(error)" }
    if let job = JobLog.current { text = job.line(message, level: level ?? (error == nil ? .INFO : .ERR), fields: fields) }
    // One write for each line, because several jobs append to the file.
    if let text { FileHandle.standardError.write(Data((text + "\n").utf8)) }
}
/// How a run ended: one log line in a job, `terminal` on stdout otherwise.
func logResult(_ message: String, level: LogLevel = .INFO, _ fields: [String: Any] = [:], terminal: String) {
    if JobLog.current == nil { print(terminal) } else { log(message, level: level, fields) }
}
/// JSON prints a Double such as 57.24 with 17 digits, and a Decimal as written.
func decimal(_ value: Double) -> Any { Decimal(string: number(value)).map { $0 as Any } ?? NSNull() }
