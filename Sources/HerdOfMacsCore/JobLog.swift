import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

/// Written to the log as spelled here.
package enum LogLevel: String, CaseIterable {
    case ERR, WARN, INFO, DEBUG
    var severity: Int { -Self.allCases.firstIndex(of: self)! }
}

/// The log that all background jobs share: one JSON object a line, with the time in UTC first, then the level.
package final class JobLog: @unchecked Sendable {
    package static let file = path(home: URL(fileURLWithPath: ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()))
    /// Until 0.14.0, and in 0.15.1. A job that an update did not rewrite still starts with one of them.
    static let old = ["/tmp/herdofmacs.jsonl", file.replacingOccurrences(of: ".log", with: ".jsonl", options: [.anchored, .backwards])]
    /// The installed jobs say where the log is. XDG_STATE_HOME only counts when `installing` or before that, because Finder,
    /// launchd and an update do not know it.
    static func path(home: URL, environment: [String: String] = ProcessInfo.processInfo.environment, installing: Bool = false) -> String {
        let name = "/herdofmacs/herdofmacs.log", before = "/herdofmacs/herdofmacs.jsonl"
        let chosen = environment["XDG_STATE_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0).path + name : nil }
        if installing, let chosen { return chosen }
        let job = NSDictionary(contentsOf: home.appendingPathComponent("Library/LaunchAgents/\(Paths.label).healthcheck.plist"))
        if let installed = job?["StandardOutPath"] as? String, let end = [name, before].first(where: installed.hasSuffix) { return installed.dropLast(end.count) + name }
        return chosen ?? home.appendingPathComponent(".local/state").path + name
    }
    /// Creates the folder if needed, and closes it to other accounts. launchd creates a missing one open to all.
    static func protect(_ folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
    }
    /// Holds the job's name. The launchd jobs and the menu bar app's update set it; in a terminal, messages stay text.
    package static let variable = "HERDOFMACS_LOG_JOB"
    /// Only `openForMenuBar` changes it, before the app starts anything else.
    private(set) static var current = ProcessInfo.processInfo.environment[variable].map { JobLog(job: $0) }
    /// launchd sends a job's stderr to the log. Nothing does that for the app, whose stderr also has AppKit's own text.
    package static func openForMenuBar() {
        try? protect(URL(fileURLWithPath: file).deletingLastPathComponent())
        current = JobLog(job: "menu-bar", path: file)
    }
    /// Appends, because several processes write to the file.
    package static func handle(_ path: String = file) -> FileHandle? {
        let descriptor = open(path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
        return descriptor < 0 ? nil : FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }
    /// A loop that retries every few seconds repeats its error. One line an hour is enough, with the number left out.
    static let repeatInterval: TimeInterval = 3600
    let job: String
    /// Nil writes to stderr.
    private let path: String?
    private let lock = NSLock()
    private var problems: [String: (logged: Date, skipped: Int)] = [:]
    init(job: String, path: String? = nil) { self.job = job; self.path = path }
    /// One write for each line, so that lines of two processes never mix.
    func write(_ line: String) {
        if path == nil { LogRotation.standard?.follow() }
        (path.flatMap(Self.handle) ?? .standardError).write(Data((line + "\n").utf8))
    }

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
        let time = Self.time(now)
        // JSONSerialization cannot put a key first, so these two are written by hand.
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return "{\"time\":\"\(time)\",\"level\":\"\(level.rawValue)\"," + String(decoding: data.dropFirst(), as: UTF8.self)
    }
    /// All have one length and one time zone, so their order as text is their order in time.
    static func time(_ date: Date) -> String {
        ISO8601DateFormatter.string(from: date, timeZone: TimeZone(identifier: "UTC")!, formatOptions: [.withInternetDateTime, .withFractionalSeconds])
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
package func log(_ message: String, error: Error? = nil, level: LogLevel? = nil, _ fields: [String: Any] = [:]) {
    guard let job = JobLog.current else { return FileHandle.standardError.write(Data((message + (error.map { ": \($0)" } ?? "") + "\n").utf8)) }
    var fields = fields
    if let error { fields["error"] = "\(error)" }
    if let line = job.line(message, level: level ?? (error == nil ? .INFO : .ERR), fields: fields) { job.write(line) }
}
/// How a run ended: one log line in a job, `terminal` on stdout otherwise.
func logResult(_ message: String, level: LogLevel = .INFO, _ fields: [String: Any] = [:], terminal: String) {
    if JobLog.current == nil { print(terminal) } else { log(message, level: level, fields) }
}
/// JSON prints a Double such as 57.24 with 17 digits, and a Decimal as written.
func decimal(_ value: Double) -> Any { Decimal(string: number(value)).map { $0 as Any } ?? NSNull() }
