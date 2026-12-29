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

extension Database {
    func compact(now: Date = Date()) throws {
        try query("DELETE FROM metric_minutes WHERE minute < ?", [.number(now.timeIntervalSince1970 - 7 * 86400)])
        let cutoff = String(stamp(now.addingTimeInterval(-7 * 86400)).prefix(10))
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
        for metric in first.keys where metric != "id" && metric != "timestamp" {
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
