import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

package enum MacState: String, CaseIterable { case ok, update, alert, stopped }

/// A part's hottest sensor in °C now, and its means over 5 and 15 minutes.
package struct Temperature: Sendable { package let name: String, now: Double, five, fifteen: Double? }

/// What the menu bar window shows, apart from the live readings.
package struct Dashboard: Sendable {
    package let state: MacState
    /// Tells the two kinds of `alert` apart: critical, or only degraded.
    package let critical: Bool
    package let title: String
    package let detail: String
    /// Fixes the problem in `detail` when pasted in a terminal.
    package let command: String?
    package let newVersion: String?
    /// Why `newVersion` cannot be installed now.
    package let updateBlock: String?
    /// Why the last update went back to this version, until a newer one is out.
    package let updateFailure: String?
    package let minutes: [MetricMinute]
    /// `good` is nil for a value that is neither good nor bad.
    package let rows: [(name: String, value: String, good: Bool?)]
    package let temperatures: [Temperature]
    /// The version of the app that shows this, and of the bot, the one job that keeps running. Without a bot, `jobs` is the installed version.
    package let ui, jobs: String
    /// Whether herd turns Tailscale back on. nil on a Mac that does not need Tailscale.
    package let tailscale: Bool?
}

/// The menu bar app's only entry point into the core. Call `sample` from one queue:
/// only that method changes state.
package final class Monitor: @unchecked Sendable {
    let paths: Paths
    let runner: Running
    private let sampler = SystemSampler()
    private var aggregator = MinuteAggregator()

    package convenience init() throws { self.init(paths: try Paths(), runner: ProcessRunner()) }
    init(paths: Paths, runner: Running) { self.paths = paths; self.runner = runner }

    /// `herd run update --app` exits with this when it changed nothing and its output says what to do first.
    package static let updateRefused: Int32 = 75
    package var program: URL { paths.program }
    /// The name of `herd run update --app` in the log.
    package static let updateJob = "update-app"
    /// What the window says when `herd run update --app` has ended. `log` is what the log gained since the start.
    package static func updateResult(status: Int32, log: String, path: String) -> String {
        let last = JobLog.last(updateJob, in: log)
        if [0, updateRefused].contains(status), let last { return last }
        if status == 0 { return "The update finished." }
        return "The update failed. \(last ?? "To see why, run this in a terminal on this Mac: herd run update --app")\nLog: \(path)"
    }

    private var version: String? { paths.installedAppVersion }

    /// Takes one reading, stores each finished minute and says when to read again.
    package func sample(now: Date = Date()) -> (sample: MetricSample, next: TimeInterval) {
        let sample = sampler.read(now: now)
        if let minute = aggregator.add(sample, at: now) {
            do { try Database(paths.database).insert(minute) } catch { log("Cannot store readings", error: error) }
        }
        // CPU and network need two readings, so the second one never waits 30 seconds.
        return (sample, sample[.cpu] == nil ? 3 : SystemSampler.interval)
    }

    package func dashboard(latestRelease: String?, now: Date = Date()) -> Dashboard {
        let database = try? Database(paths.database, readOnly: true)
        let check = try? database?.query("""
            SELECT *, strftime('%s', timestamp, 'utc') AS epoch FROM health_checks ORDER BY id DESC LIMIT 1
            """).first
        let age = (check?["epoch"]?.double).map { now.timeIntervalSince1970 - $0 }
        let failed = FailedUpdate(paths).flatMap { failed in version.flatMap { Self.isNewer(failed.version, than: $0) ? failed : nil } }
        let newVersion = version.flatMap { current in latestRelease.flatMap { Self.isNewer($0, than: failed?.version ?? current) ? $0 : nil } }
        let state = Self.state(age: age, health: check?["overall_status"]?.string, hasUpdate: newVersion != nil)
        let checked = age.map { "Last health check \(Self.ago($0))" } ?? "No health check yet. Run herd install in Terminal."
        let problems = Readings.problems(check)
        let title: String, detail: String
        let busy = check?["overall_status"]?.string == "BUSY", good = busy ? "Busy" : "All good", reason = busy ? problems.joined(separator: "\n") : checked
        switch state {
        case .ok: (title, detail) = (good, reason)
        case .update: (title, detail) = (good + ", update ready", reason)
        case .alert: (title, detail) = ("This Mac needs attention", problems.isEmpty ? "Run herd get status in Terminal for the reasons" : problems.joined(separator: "\n").replacingOccurrences(of: Credentials.unlockHint, with: ""))
        case .stopped: (title, detail) = ("Background jobs stopped", checked)
        }
        func isShown(_ text: String) -> Bool { state == .alert && problems.contains { $0.contains(text) } }
        let updateBlock = newVersion.flatMap { isShown("\(HealthCollector.secrets) · unavailable") ? "Version \($0) is ready. It can be installed once the Telegram secrets are readable." : nil }
        return Dashboard(state: state, critical: check?["overall_status"]?.string == "CRITICAL", title: title, detail: detail,
                         command: isShown(Credentials.unlockHint) ? Credentials.unlockCommand : nil,
                         newVersion: newVersion, updateBlock: updateBlock, updateFailure: newVersion == nil ? failed?.text : nil,
                         minutes: (try? database?.minutes(since: now.addingTimeInterval(-3600))) ?? [],
                         rows: [("Disk free", disk(), nil), lastUpdate(database), bot()], temperatures: temperatures(database, now: now),
                         ui: Application.release, jobs: paths.botVersion(runner) ?? version ?? Application.release, tailscale: tailscale())
    }

    /// Health checks run every minute, so 10 minutes without one means that the jobs stopped.
    static func state(age: Double?, health: String?, hasUpdate: Bool) -> MacState {
        guard let age, age <= 600 else { return .stopped }
        if health == "CRITICAL" || health == "DEGRADED" { return .alert }
        return hasUpdate ? .update : .ok
    }
    static func ago(_ seconds: Double) -> String {
        let (count, unit) = seconds < 60 ? (max(0, Int(seconds)), "second") : seconds < 3600 ? (Int(seconds / 60), "minute")
            : seconds < 86400 ? (Int(seconds / 3600), "hour") : (Int(seconds / 86400), "day")
        return "\(count) \(unit)\(count == 1 ? "" : "s") ago"
    }
    static func isNewer(_ tag: String, than current: String) -> Bool {
        func parts(_ text: String) -> [Int]? {
            let fields = text.split(separator: ".", omittingEmptySubsequences: false), numbers = fields.compactMap { Int($0) }
            return fields.count == 3 && numbers.count == 3 ? numbers : nil
        }
        guard let new = parts(tag), let old = parts(current) else { return false }
        return old.lexicographicallyPrecedes(new)
    }

    /// The newest published version, or nil when GitHub cannot be read.
    package static func latestRelease(session: URLSession = .shared) async -> String? {
        struct Release: Decodable { let tag_name: String }
        guard let url = URL(string: "https://api.github.com/repos/herdofmacs/herdofmacs/releases/latest"),
              let (data, response) = try? await session.data(from: url), (response as? HTTPURLResponse)?.statusCode == 200,
              let tag = (try? JSONDecoder().decode(Release.self, from: data))?.tag_name, tag.hasPrefix("v") else { return nil }
        return String(tag.dropFirst())
    }

    /// The same parts in the same order on every Mac.
    func temperatures(_ database: Database?, now: Date, map: SensorMap = .current) -> [Temperature] {
        guard let sensors = try? database?.sensorHistory(now: now, map: map), sensors.isFresh(at: now, within: 600) else { return [] }
        let levels = sensors.levels
        return [SensorPart.cpu, .gpu, .memory, .insideCase, .chip].compactMap { part in
            levels.first { $0.part == part }.map { Temperature(name: part.rawValue, now: $0.now, five: $0.five, fifteen: $0.fifteen) }
        }
    }
    private func disk() -> String {
        guard let values = try? FileManager.default.attributesOfFileSystem(forPath: paths.home.path),
              let free = (values[.systemFreeSize] as? NSNumber)?.doubleValue, let size = (values[.systemSize] as? NSNumber)?.doubleValue else { return "Unknown" }
        return "\(Int(free / 1e9)) GB of \(Int(size / 1e9)) GB"
    }
    private func lastUpdate(_ database: Database?) -> (String, String, Bool?) {
        let name = "Last software update"
        guard let row = try? database?.query("SELECT started_at, status FROM update_runs WHERE dry_run IS NOT 1 ORDER BY id DESC LIMIT 1").first,
              let started = row["started_at"]?.string, let status = row["status"]?.string else { return (name, "Never", nil) }
        return (name, "\(started.prefix(16)), \(status == "OK" ? "OK" : status.lowercased())", status == "RUNNING" ? nil : status == "OK")
    }
    private func tailscale() -> Bool? {
        guard let settings = try? Settings.load(paths), settings.telegramEnabled, [.gateway, .client].contains(settings.telegramRole) else { return nil }
        return settings.tailscaleAutoRestart
    }
    package func setTailscale(_ on: Bool) throws { try Settings.setTailscaleAutoRestart(on, paths) }
    private func bot() -> (String, String, Bool?) {
        let name = "Telegram bot"
        guard (try? Settings.load(paths).telegramEnabled) != false else { return (name, "Off", nil) }
        guard (try? Settings.load(paths).runsBot) != false else { return (name, "Alerts only", nil) }
        let state = (try? runner.output("launchctl", ["print", "gui/\(getuid())/\(Paths.label).bot"], timeout: 5)) ?? ""
        return state.contains("state = running") ? (name, "Running", true) : (name, "Stopped", false)
    }
}
