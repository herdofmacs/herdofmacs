import Foundation

private typealias Reading = [String: SQLValue]

private func whole(_ value: Double) -> String {
    String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), value.rounded(.down))
}

private let hourlyLoad = """
    (SELECT avg(load_avg_1) FROM health_checks
     WHERE timestamp > datetime(sample.timestamp, '-1 hour') AND timestamp <= sample.timestamp) AS load_avg_60
    """

private struct Metric {
    let label: String
    let value: (Reading) -> Double?
    let format: (Double) -> String

    init(_ label: String, _ column: String, format: @escaping (Double) -> String = number,
         convert: @escaping (Double) -> Double = { $0 }) {
        self.label = label
        self.format = format
        value = { row in
            guard let raw = row[column]?.double, raw.isFinite else { return nil }
            return convert(raw)
        }
    }

    private static func gibibytes(_ pages: Double) -> Double { pages * Double(getpagesize()) / 1073741824 }

    static let cpu = Metric("CPU %", "cpu_idle_pct", convert: { 100 - $0 })
    static let load = Metric("Load 1m", "load_avg_1")
    static let load5 = Metric("Load 5m", "load_avg_5")
    static let load60 = Metric("Load 60m", "load_avg_60")
    static let loads: [Metric] = [.load, .load5, .load60]
    static let active = Metric("Active GiB", "memory_active_pages", convert: gibibytes)
    static let free = Metric("Free GiB", "memory_free_pages", convert: gibibytes)
    static let compressed = Metric("Compressed GiB", "memory_compressed_pages", convert: gibibytes)
    static let swap = Metric("Swap MiB", "swap_used_mb")
    static let temperature = Metric("Die °C", "cpu_die_temp_avg", format: whole)
    static let peak = Metric("Hottest °C", "cpu_die_temp_max", format: whole)
    static let power = Metric("Chip W", "combined_power_mw", convert: { $0 / 1000 })
    static let summary: [Metric] = [.temperature, .cpu, .active, .swap, .power]

    func display(_ row: Reading) -> String { value(row).map(format) ?? "N/A" }

    func mean(_ rows: [Reading]) -> Double? {
        let samples = rows.compactMap(value)
        return samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
    }
}

extension CommandDispatcher {
    func healthReply(_ command: ParsedCommand, now: Date = Date()) throws -> BotReply {
        try command.validateArity(command.name == "history" ? 0...1 : 0...0)
        guard let count = Int(command.arguments.first ?? "5"), count > 0 else {
            throw VitalsError("History count must be a positive integer")
        }
        let db = FileManager.default.fileExists(atPath: paths.database.path) ? try Database(paths.database, readOnly: true) : nil
        let columns = command.name == "load" ? "timestamp, cpu_cores, load_avg_1, load_avg_5, \(hourlyLoad)" : "*"
        let day = try db?.query("""
            SELECT \(columns), strftime('%s', timestamp, 'utc') AS epoch FROM health_checks AS sample
            WHERE timestamp > ? AND timestamp <= ? ORDER BY timestamp DESC, id DESC
            """, [.text(stamp(now.addingTimeInterval(-86400))), .text(stamp(now))]) ?? []
        let reports = HealthReports(name: settings.machineName, day: day, now: now, db: db)
        var blocks: [ReportBlock]
        switch command.name {
        case "status", "detail":
            let latest: Reading
            if let row = day.first, let epoch = row["epoch"]?.double, now.timeIntervalSince1970 - epoch <= 120 {
                latest = row
            } else {
                latest = HealthCollector(runner: runner, settings: settings, home: paths.home).collect(now: now).values
            }
            blocks = try reports.summary(latest)
            if command.name == "detail" {
                blocks += reports.detail(latest)
                blocks += [.heading("🌐 Network"), network()]
            } else {
                blocks += reports.percentiles(latest)
            }
            let signIns = SignIns(paths: paths, runner: runner, now: now)
            let key = CredentialKey(home: paths.home, settings: settings, runner: runner, now: now)
            blocks.append(.heading("Sign-ins"))
            blocks.append(.table([["Service", "Status"], ["Claude", signIns.claude()],
                                  ["Codex", signIns.codex(detail: command.name == "detail")],
                                  ["Telegram", key.report()]]))
            if let access = AppManagement(paths: paths, runner: runner).status() {
                blocks.append(.heading("Permissions"))
                blocks.append(.table([["Permission", "Status"], ["App Management", access]]))
            }
        case "history":
            let rows = try db?.query("""
                SELECT * FROM health_checks
                WHERE timestamp <= ? ORDER BY timestamp DESC, id DESC LIMIT ?
                """, [.text(stamp(now)), .number(Double(min(count, 20)))]) ?? []
            guard let latest = rows.first else { return BotReply(text: "No health check data available yet.") }
            blocks = try reports.history(rows) + reports.percentiles(latest)
        default:
            guard let latest = day.first else { return BotReply(text: "No health checks in the last 24h.") }
            blocks = try reports.trends(command.name, latest: latest)
        }
        return BotReply(text: blocks.map(\.plain).joined(separator: "\n\n"), blocks: blocks)
    }
}

private struct HealthReports {
    let name: String
    let day: [Reading]
    let now: Date
    let db: Database?

    func health(_ row: Reading) -> String {
        switch row["overall_status"]?.string {
        case "HEALTHY": return "🟢 HEALTHY"
        case "DEGRADED": return "🟠 DEGRADED"
        case "CRITICAL": return "🔴 CRITICAL"
        default: return "⚪ Unknown"
        }
    }

    func loads(_ row: Reading) throws -> [String] {
        var sample = row
        if sample["load_avg_60"] == nil {
            sample["load_avg_60"] = try db?.query("SELECT \(hourlyLoad) FROM (SELECT ? AS timestamp) AS sample",
                                                  [row["timestamp"] ?? .null]).first?["load_avg_60"]
        }
        return Metric.loads.map { $0.display(sample) }
    }

    func cores(_ row: Reading) -> String { row["cpu_cores"]?.double.map(whole) ?? "N/A" }

    func loadNow(_ row: Reading) throws -> [ReportBlock] {
        [.table([["Load", "1m", "5m", "60m mean"], ["Now"] + (try loads(row))]),
         .formatted([.italic("Cores"), .text(" · "), .bold(cores(row))])]
    }

    func summary(_ row: Reading) throws -> [ReportBlock] {
        let timestamp = row["timestamp"]?.string ?? ""
        let pressure = row["thermal_pressure"]?.string ?? "N/A"
        var blocks: [ReportBlock] = [
            .formatted([.bold(health(row)), .text(" · \(name)")]),
            .formatted([.italic(timestamp), .text(" · "), .italic("Thermal pressure"), .text(" "), .bold(pressure)])
        ]
        blocks += try loadNow(row)
        let watts = day.compactMap(Metric.power.value)
        if !watts.isEmpty {
            let mean = watts.reduce(0, +) / Double(watts.count)
            blocks.append(.formatted([.italic("⚡ Chip"), .text(" · "), .bold("\(number(mean)) W"), .text(" mean · "),
                                      .bold("~\(number(24 * mean)) Wh"), .text(" / 24h (\(watts.count) samples)")]))
        } else {
            blocks.append(.formatted([.italic("⚡ Chip"), .text(" · No power readings in the last 24h")]))
        }
        return blocks
    }

    func statistics(_ metrics: [Metric], latest: Reading, windows: [(String, [Reading])] = []) -> ReportBlock {
        var rows = [["Window"] + metrics.map(\.label), ["Now"] + metrics.map { $0.display(latest) }]
        for (label, samples) in windows {
            rows.append([label] + metrics.map { metric in metric.mean(samples).map(metric.format) ?? "N/A" })
        }
        let stats = metrics.map { SampleStats(day.compactMap($0.value)) }
        for (label, key) in [("p50", \SampleStats.p50), ("p90", \.p90), ("p99", \.p99)] {
            rows.append([label] + zip(metrics, stats).map { metric, sample in
                sample.map { metric.format($0[keyPath: key]) } ?? "N/A"
            })
        }
        return .table(rows)
    }

    func percentiles(_ latest: Reading) -> [ReportBlock] {
        [.heading("Last 24h · \(day.count) checks"), statistics(Metric.summary, latest: latest)]
    }

    func detail(_ row: Reading) -> [ReportBlock] {
        func field(_ key: String) -> String { row[key]?.string ?? "N/A" }
        let end = row["epoch"]?.double ?? now.timeIntervalSince1970
        let windows = [1, 5, 60].map { minutes in
            let start = end - Double(minutes * 60)
            return ("\(minutes)m mean", day.filter { ($0["epoch"]?.double ?? 0) > start })
        }
        func table(_ metrics: [Metric]) -> ReportBlock {
            statistics(metrics, latest: row, windows: windows)
        }
        func labeled(_ name: String, _ value: String) -> ReportBlock {
            .formatted([.italic(name), .text(" · "), .bold(value)])
        }
        let throttled = row["thermal_throttled"]?.double.map { $0 == 1 ? "Yes" : "No" } ?? "N/A"
        let memory = row["memory_total_gb"]?.double.map(whole) ?? "N/A"
        return [
            .paragraph("Means end at the latest check · Percentiles cover 24h"),
            .heading("🌡 Temperature"),
            table([.temperature, .peak]),
            labeled("Throttled", throttled),
            labeled("CPU", "\(cores(row)) cores"),
            table([.cpu, Metric("User %", "cpu_user_pct"), Metric("System %", "cpu_sys_pct"), Metric("Idle %", "cpu_idle_pct")]),
            .heading("Efficiency and performance cores"),
            table([Metric("E busy %", "e_cluster_idle_pct", convert: { 100 - $0 }),
                   Metric("P busy %", "p_cluster_idle_pct", convert: { 100 - $0 }),
                   Metric("E MHz", "e_cluster_freq_mhz"), Metric("P MHz", "p_cluster_freq_mhz")]),
            .heading("Load"),
            table([.load, .load5, Metric("Load 15m", "load_avg_15")]),
            labeled("Memory", "\(memory) GiB"),
            table([.active, .free, .compressed, .swap]),
            labeled("⚡ Power", field("power_source")),
            table([Metric("Chip mW", "combined_power_mw"), Metric("CPU mW", "cpu_power_mw"), Metric("GPU mW", "gpu_power_mw")]),
            labeled("Disk SMART", field("disk_smart_status"))
        ]
    }

    func history(_ rows: [Reading]) throws -> [ReportBlock] {
        let stamps = rows.map { $0["timestamp"]?.string ?? "" }
        let date = stamps.first?.prefix(10) ?? ""
        let sameDate = stamps.allSatisfy { $0.hasPrefix(date) }
        let times = stamps.map { String($0.dropFirst(sameDate ? 11 : 5)) }
        let checks = try zip(times, rows).map { time, row in
            [time, health(row), row["thermal_pressure"]?.string ?? "N/A"] + (try loads(row))
        }
        let metrics = zip(times, rows).map { time, row in [time] + Metric.summary.map { $0.display(row) } }
        return [.heading("\(name) · Recent checks" + (sameDate ? " · \(date)" : "")),
                .table([["Time", "Health", "Pressure", "Load 1m", "5m", "60m mean"]] + checks),
                .table([["Time"] + Metric.summary.map(\.label)] + metrics)]
    }

    func trends(_ command: String, latest: Reading) throws -> [ReportBlock] {
        let metrics: [Metric]
        switch command {
        case "cpu": metrics = [.cpu, .load]
        case "load": metrics = Metric.loads
        case "memory": metrics = [.active, .free, .compressed, .swap]
        case "swap": metrics = [.swap]
        default: metrics = [.temperature, .peak, .power]
        }
        var hours = Array(repeating: [Reading](), count: 24)
        for row in day {
            guard let epoch = row["epoch"]?.double else { continue }
            let index = 23 - Int((now.timeIntervalSince1970 - epoch) / 3600)
            if hours.indices.contains(index) { hours[index].append(row) }
        }
        var blocks: [ReportBlock] = [.heading("\(name) · \(command == "cpu" ? "CPU" : command.capitalized) · 24h")]
        if command == "load" {
            blocks.append(.heading(latest["timestamp"]?.string ?? "Time unavailable"))
            blocks += try loadNow(latest)
        }
        blocks.append(.paragraph("Hourly means, oldest → newest · Dots mark gaps"))
        for metric in metrics {
            let means = hours.map(metric.mean)
            let values = means.compactMap { $0 }
            guard let low = values.min(), let high = values.max() else {
                blocks.append(.formatted([.italic(metric.label), .text(" · No readings")]))
                continue
            }
            let minimum = metric.format(low), maximum = metric.format(high)
            let levels = Array("▁▂▃▄▅▆▇█")
            let chart = means.map { value -> Character in
                guard let value else { return "·" }
                return minimum == maximum ? "▄" : levels[Int(((value - low) / (high - low) * 7).rounded())]
            }
            blocks.append(.formatted([.italic(metric.label), .text(" · "), .bold(minimum), .text(" to "), .bold(maximum)]))
            blocks.append(.chart(String(chart)))
        }
        return blocks
    }
}
