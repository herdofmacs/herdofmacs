import Foundation

struct SampleStats {
    let mean: Double
    let p50: Double
    let p90: Double
    let p99: Double

    init?(_ samples: [Double]) {
        guard !samples.isEmpty else { return nil }
        let sorted = samples.sorted()
        func rank(_ percent: Int) -> Double { sorted[(percent * sorted.count - 1) / 100] }
        mean = samples.reduce(0, +) / Double(samples.count)
        p50 = rank(50)
        p90 = rank(90)
        p99 = rank(99)
    }
}

/// Stored checks, newest first. Each needs `epoch`.
struct Readings {
    typealias Row = [String: SQLValue]
    let rows: [Row]
    init(_ rows: [Row]) { self.rows = rows }

    private func age(_ row: Row) -> Double { (rows.first?["epoch"]?.double ?? 0) - (row["epoch"]?.double ?? 0) }
    func window(_ ages: Range<Double>) -> [Row] { rows.filter { ages.contains(age($0)) } }

    /// Seconds that `matches` has held up to the newest check. Five minutes without a match end the run, so sleep does too.
    func streak(_ matches: (Row) -> Bool) -> Double {
        var start = 0.0
        for row in rows {
            let age = age(row)
            if age - start > 300 { break }
            if matches(row) { start = age }
        }
        return start
    }

    /// The problems a check stored. NULL means none, or a check from an older version.
    static func problems(_ row: Row?) -> [String] {
        guard case .text(let text)? = row?["issues"] else { return [] }
        return text.components(separatedBy: "\n")
    }

    /// The newest check's problems. Each measured one says how long it has lasted.
    func issues() -> [String] {
        func names(_ row: Row) -> [(name: String, line: String)] {
            Self.problems(row).map { ($0.dropFirst(2).components(separatedBy: " · ")[0], $0) }
        }
        guard let latest = rows.first else { return [] }
        return names(latest).map { name, line in
            var parts = line.components(separatedBy: " · ")
            // The battery line already says how much time is left.
            guard parts.count > 1, name != "Battery" else { return line }
            parts[1] += lasting(streak { row in names(row).contains { $0.name == name } })
            return parts.joined(separator: " · ")
        }
    }
}

/// How long something has lasted, as a suffix. Checks run once a minute.
func lasting(_ seconds: Double) -> String {
    seconds < 60 ? " just now" : seconds >= 86100 ? " for 24h or more" : " for \(span(seconds))"
}

extension Database {
    /// The checks of the last 24 hours, newest first.
    func lastDay(now: Date) throws -> [Readings.Row] {
        try query("""
            SELECT *, strftime('%s', timestamp, 'utc') AS epoch FROM health_checks
            WHERE timestamp > ? AND timestamp <= ? ORDER BY timestamp DESC, id DESC
            """, [.text(stamp(now.addingTimeInterval(-86400))), .text(stamp(now))])
    }

    func compact(now: Date = Date()) throws {
        try query("DELETE FROM metric_minutes WHERE minute < ?", [.number(now.timeIntervalSince1970 - 7 * 86400)])
        let cutoff = String(stamp(now.addingTimeInterval(-7 * 86400)).prefix(10))
        try compactSensors(before: cutoff)
        let days = try query("""
            SELECT DISTINCT date(timestamp) AS day FROM health_checks
            WHERE timestamp < ? AND date(timestamp) = substr(timestamp, 1, 10) ORDER BY day
            """, [.text(cutoff)])
        for day in days.compactMap({ $0["day"]?.string }) {
            // One day per transaction keeps the writer lock short during the first backfill.
            try query("BEGIN IMMEDIATE")
            do {
                try compact(day: day)
                try query("COMMIT")
            } catch {
                _ = try? query("ROLLBACK")
                throw error
            }
        }
    }

    private func compact(day: String) throws {
        let filter = "timestamp >= ? AND timestamp < date(?, '+1 day') AND date(timestamp) = ?"
        let bounds = Array(repeating: SQLValue.text(day), count: 3)
        let rows = try query("SELECT * FROM health_checks WHERE " + filter, bounds)
        guard let first = rows.first else { return }
        for metric in first.keys where !["id", "timestamp", "issues"].contains(metric) {
            var samples: [Double] = []
            var counts: [String: Int] = [:]
            for row in rows {
                switch row[metric] {
                case .number(let value): samples.append(value)
                case .text(let state): counts[state, default: 0] += 1
                default: break
                }
            }
            if let stats = SampleStats(samples) {
                try query("""
                    INSERT INTO health_daily(day,metric,samples,mean,p50,p90,p99) VALUES (?,?,?,?,?,?,?)
                    """, [.text(day), .text(metric), .number(Double(samples.count)), .number(stats.mean),
                          .number(stats.p50), .number(stats.p90), .number(stats.p99)])
            }
            for (state, count) in counts {
                try query("INSERT INTO health_daily(day,metric,state,samples) VALUES (?,?,?,?)",
                          [.text(day), .text(metric), .text(state), .number(Double(count))])
            }
        }
        try query("DELETE FROM health_checks WHERE " + filter, bounds)
    }
}
