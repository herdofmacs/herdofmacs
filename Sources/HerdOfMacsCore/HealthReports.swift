import Foundation

private typealias Reading = Readings.Row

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
    /// The label carries the core count: "Load /10" is full at 10.
    static func load(_ row: Reading) -> Metric {
        Metric("Load" + (row["cpu_cores"]?.double.map { " /\(whole($0))" } ?? ""), "load_avg_1")
    }
    static let active = Metric("Active GiB", "memory_active_pages", convert: gibibytes)
    static let free = Metric("Free GiB", "memory_free_pages", convert: gibibytes)
    static let compressed = Metric("Compressed GiB", "memory_compressed_pages", convert: gibibytes)
    static let swap = Metric("Swap GiB", "swap_used_mb", convert: { $0 / 1024 })
    static let temperature = Metric("Chip avg °C", "cpu_die_temp_avg", format: whole)
    static let peak = Metric("Chip hottest °C", "cpu_die_temp_max", format: whole)
    static let power = Metric("Chip W", "combined_power_mw", convert: { $0 / 1000 })
    static func summary(_ row: Reading) -> [Metric] { [.load(row), .cpu, .temperature, .power] }

    func display(_ row: Reading) -> String { value(row).map(format) ?? "N/A" }

    func mean(_ rows: [Reading]) -> Double? {
        let samples = rows.compactMap(value)
        return samples.isEmpty ? nil : samples.reduce(0, +) / Double(samples.count)
    }
}

private func light(_ status: String?) -> (color: String, label: String) {
    switch status {
    case "HEALTHY": return ("🟢", "HEALTHY")
    case "DEGRADED": return ("🟠", "DEGRADED")
    case "CRITICAL": return ("🔴", "CRITICAL")
    default: return ("⚪", "Unknown")
    }
}

extension ReportBlock {
    /// The first lines of alerts, /read_status and /read_vitals.
    static func health(_ name: String, _ status: String?, at time: String) -> ReportBlock {
        let (color, label) = light(status)
        return .formatted([.text("\(color) "), .bold(name), .text(" · \(label)\n"), .italic(time)])
    }
}

extension CommandDispatcher {
    func healthReply(_ command: ParsedCommand, now: Date = Date(), map: SensorMap = .current) throws -> BotReply {
        let report = command.name.replacingOccurrences(of: "read_", with: "")
        try command.validateArity(report == "history" ? 0...1 : 0...0)
        guard let count = Int(command.arguments.first ?? "5"), count > 0 else {
            throw VitalsError("History count must be a positive integer")
        }
        let db = FileManager.default.fileExists(atPath: paths.database.path) ? try Database(paths.database, readOnly: true) : nil
        let day = try db?.lastDay(now: now) ?? []
        let reports = HealthReports(settings: settings, day: day, now: now)
        // The tables are missing until the first check after an update.
        var sensors = (try? db?.sensorHistory(now: now, map: map)) ?? SensorHistory()
        var blocks: [ReportBlock]
        switch report {
        case "status", "vitals":
            var current = reports
            if day.first?["epoch"]?.double.map({ now.timeIntervalSince1970 - $0 <= 120 }) != true {
                let report = HealthCollector(runner: runner, settings: settings, map: map, home: paths.home)
                    .collect(now: now, previous: day.first, hottest: sensors.hottest(at: now))
                if let sample = report.temperatures { sensors.add(sample, at: now, map: map) }
                var fresh = report.values
                fresh["epoch"] = .number(now.timeIntervalSince1970)
                current = HealthReports(settings: settings, day: [fresh] + day, now: now)
            }
            blocks = current.summary()
            if report == "vitals" {
                blocks += current.vitals()
                blocks += [.heading("🌐 Network"), network()]
            } else {
                blocks.append(current.overview(Metric.summary(current.latest)))
            }
            blocks += temperatures(sensors.levels.prefix(report == "vitals" ? SensorPart.allCases.count : 5))
            let signIns = SignIns(paths: paths, runner: runner, now: now)
            let key = CredentialKey(home: paths.home, settings: settings, runner: runner, now: now)
            blocks.append(.heading("Sign-ins"))
            blocks.append(.table([["Service", "Status"], ["Claude", signIns.claude()],
                                  ["Codex", signIns.codex(detail: report == "vitals")],
                                  ["Telegram", key.report()]]))
            if let access = AppManagement(paths: paths, runner: runner).status() {
                blocks.append(.heading("Permissions"))
                blocks.append(.table([["Permission", "Status"], ["App Management", access]]))
            }
            if report == "vitals" { blocks.append(.formatted([.italic(Application.version)])) }
        case "history":
            let rows = try db?.query("""
                SELECT * FROM health_checks
                WHERE timestamp <= ? ORDER BY timestamp DESC, id DESC LIMIT ?
                """, [.text(stamp(now)), .number(Double(min(count, 20)))]) ?? []
            guard !rows.isEmpty else { return BotReply(text: "No health check data available yet.") }
            blocks = reports.history(rows)
            if !day.isEmpty { blocks.append(reports.overview(Metric.summary(reports.latest))) }
        default:
            guard !day.isEmpty else { return BotReply(text: "No health checks in the last 24h.") }
            blocks = reports.trends(report)
            if report == "thermals" { blocks.insert(contentsOf: thermals(sensors, steady: (try? db?.steadySensors(now: now, map: map)) ?? 0), at: 1) }
        }
        return BotReply(blocks: blocks)
    }

    /// Like the load averages: a high 15m says that a part has been hot for a while, and a high 1m alone that it just became so.
    private func temperatures(_ levels: ArraySlice<SensorHistory.Level>) -> [ReportBlock] {
        guard !levels.isEmpty else { return [] }
        return [.table([["Hottest °C", "1m", "5m", "15m"]] + levels.map { [$0.part.rawValue, whole($0.now)] + [$0.five, $0.fifteen].map { $0.map(whole) ?? "N/A" } })]
    }

    private func thermals(_ sensors: SensorHistory, steady: Int) -> [ReportBlock] {
        guard let newest = sensors.newest else { return [] }
        func change(_ value: Double?) -> String {
            guard let value else { return "N/A" }
            let degrees = Int(value.rounded())
            return degrees > 0 ? "+\(degrees)" : "\(degrees)"
        }
        var blocks: [ReportBlock] = [.paragraph("°C at \(stamp(Date(timeIntervalSince1970: newest))), and the change from 15m and 1h before")]
        blocks += sensors.levels.map { level in
            .table([[level.part.rawValue, "Now", "15m", "1h"]] + sensors.changes(level.part).map { [$0.key, whole($0.now), change($0.quarter), change($0.hour)] })
        }
        if sensors.unnamed > 0 {
            blocks.append(.paragraph("\(sensors.unnamed) more sensors have no known part" + (steady > 0 ? ", and \(steady) of them never change" : "") + ". herd temps prints them all."))
        }
        return blocks
    }
}

private struct HealthReports {
    let settings: Settings
    /// The last 24 hours, newest first.
    let day: [Reading]
    let now: Date
    var name: String { settings.machineName }
    var latest: Reading { day.first ?? [:] }
    var readings: Readings { Readings(day) }

    func health(_ row: Reading) -> String {
        let (color, label) = light(row["overall_status"]?.string)
        return "\(color) \(label)"
    }

    func cores(_ row: Reading) -> String { row["cpu_cores"]?.double.map(whole) ?? "N/A" }

    func summary() -> [ReportBlock] {
        let issues = readings.issues()
        var lines = issues
        if let percent = latest["battery_pct"]?.double, !issues.contains(where: { $0.contains(" Battery · ") }) {
            let left = latest["battery_minutes"]?.double.map { "\(span($0 * 60)) left" } ?? "no estimate yet"
            lines.append("🔋 Battery · \(whole(percent))% · \(left)")
        }
        let swap = swapLine()
        if !issues.contains(swap) { lines.append(swap) }
        return [.health(name, latest["overall_status"]?.string, at: latest["timestamp"]?.string ?? ""),
                .paragraph(lines.joined(separator: "\n")), .paragraph(energy())]
    }

    /// Swap in use is worth seeing, but the Mac is healthy until it reaches the limit in config.yaml.
    func swapLine() -> String {
        if let issue = readings.issues().first(where: { $0.contains(" Swap · ") }) { return issue }
        func used(_ row: Reading) -> Bool { !["N/A", Metric.swap.format(0)].contains(Metric.swap.display(row)) }
        guard Metric.swap.value(latest) != nil else { return "⚪ Swap · N/A" }
        guard used(latest) else { return "🟢 Swap · none" }
        return "🟡 Swap · \(Metric.swap.display(latest)) GiB\(lasting(readings.streak(used)))"
            + (change(.swap).map { ", \($0)" } ?? "") + " · degraded from \(limit(settings.swapDegraded))"
    }

    /// Measured energy: each reading covers the time since the one before it, so sleep adds nothing.
    func energy() -> String {
        var wattHours = 0.0, previous: Double?, count = 0
        for row in day.reversed() {
            guard let watts = Metric.power.value(row), let epoch = row["epoch"]?.double else { continue }
            wattHours += watts * min(epoch - (previous ?? epoch - 60), 300) / 3600
            previous = epoch
            count += 1
        }
        guard count > 0 else { return "⚡ Chip · No power readings in the last 24h" }
        func money(_ value: Double) -> String {
            value > 0 && value < 0.01 ? "under \(settings.currency)0.01" : settings.currency + number(value)
        }
        let cost = wattHours / 1000 * settings.energyPrice
        return "⚡ Chip · \(number(wattHours)) Wh in 24h · \(money(cost)) a day, \(money(cost * 365)) a year"
    }

    /// The mean of the last 15 minutes against the 15 minutes that ended an hour ago. Single readings jump too much.
    func change(_ metric: Metric) -> String? {
        let recent = readings.window(0..<900).compactMap(metric.value), before = readings.window(3600..<4500).compactMap(metric.value)
        guard recent.count >= 5, before.count >= 5 else { return nil }
        let new = recent.reduce(0, +) / Double(recent.count), old = before.reduce(0, +) / Double(before.count)
        let arrow = new > old ? "↑" : "↓"
        // A percentage of degrees Celsius means nothing.
        if metric.label == Metric.temperature.label { return abs(new - old) >= 5 ? "\(arrow) \(whole(abs(new - old))) °C in 1h" : nil }
        guard old > 0, abs(new / old - 1) >= 0.25 else { return nil }
        return "\(arrow) \(whole(abs(new / old - 1) * 100))% in 1h"
    }

    /// Now beside what is usual: the p90 of the last 24 hours without the last one, so a new problem does not hide itself.
    func overview(_ metrics: [Metric]) -> ReportBlock {
        .table([["Metric", "Now", "Usual", "Trend"]] + metrics.map { metric in
            let current = metric.display(latest)
            let samples = readings.window(3600..<86401).compactMap(metric.value)
            guard current != "N/A", samples.count >= 60, let usual = SampleStats(samples)?.p90 else {
                return [metric.label, current, "N/A", current == "N/A" ? "N/A" : "Needs more history"]
            }
            func high(_ row: Reading) -> Bool { metric.value(row).map { $0 > usual && metric.format($0) != metric.format(usual) } ?? false }
            let trend = high(latest) ? "High" + lasting(readings.streak(high)) : "Usual"
            return [metric.label, current, "up to \(metric.format(usual))", [trend, change(metric)].compactMap { $0 }.joined(separator: ", ")]
        })
    }

    func statistics(_ metrics: [Metric]) -> ReportBlock {
        let hour = readings.window(0..<3600)
        return .table([["Metric", "Now", "1h avg", "p50", "p90", "p99"]] + metrics.map { metric in
            let stats = SampleStats(day.compactMap(metric.value))
            return [metric.label, metric.display(latest)]
                + [metric.mean(hour), stats?.p50, stats?.p90, stats?.p99].map { $0.map(metric.format) ?? "N/A" }
        })
    }

    func vitals() -> [ReportBlock] {
        let row = latest
        func field(_ key: String) -> String { row[key]?.string ?? "N/A" }
        func labeled(_ name: String, _ value: String) -> ReportBlock {
            .formatted([.italic(name), .text(" · "), .bold(value)])
        }
        let throttled = row["thermal_throttled"]?.double.map { $0 == 1 ? "Yes" : "No" } ?? "N/A"
        let memory = row["memory_total_gb"]?.double.map(whole) ?? "N/A"
        return [
            .paragraph("p50, p90 and p99 cover the last 24h"),
            .heading("🌡 Temperature"),
            statistics([.temperature, .peak]),
            labeled("Throttled", throttled),
            labeled("CPU", "\(cores(row)) cores"),
            statistics([.load(row), .cpu, Metric("User %", "cpu_user_pct"), Metric("System %", "cpu_sys_pct")]),
            .heading("Efficiency and performance cores"),
            statistics([Metric("E busy %", "e_cluster_idle_pct", convert: { 100 - $0 }),
                        Metric("P busy %", "p_cluster_idle_pct", convert: { 100 - $0 }),
                        Metric("E MHz", "e_cluster_freq_mhz"), Metric("P MHz", "p_cluster_freq_mhz")]),
            labeled("Memory", "\(memory) GiB"),
            statistics([.active, .free, .compressed, .swap]),
            labeled("⚡ Power", field("power_source")),
            statistics([.power, Metric("CPU W", "cpu_power_mw", convert: { $0 / 1000 }), Metric("GPU W", "gpu_power_mw", convert: { $0 / 1000 })]),
            labeled("Disk SMART", field("disk_smart_status"))
        ]
    }

    func history(_ rows: [Reading]) -> [ReportBlock] {
        let stamps = rows.map { $0["timestamp"]?.string ?? "" }
        let date = stamps.first?.prefix(10) ?? ""
        let sameDate = stamps.allSatisfy { $0.hasPrefix(date) }
        let times = stamps.map { String($0.dropFirst(sameDate ? 11 : 5)) }
        let checks = zip(times, rows).map { time, row in [time, health(row), row["thermal_pressure"]?.string ?? "N/A"] }
        let summary = Metric.summary(rows.first ?? [:]) + [.swap]
        let metrics = zip(times, rows).map { time, row in [time] + summary.map { $0.display(row) } }
        return [.formatted([.bold(name), .italic(" · Recent checks" + (sameDate ? " · \(date)" : ""))]),
                .table([["Time", "Health", "Pressure"]] + checks),
                .table([["Time"] + summary.map(\.label)] + metrics)]
    }

    func trends(_ command: String) -> [ReportBlock] {
        let metrics: [Metric]
        switch command {
        case "cpu": metrics = [.cpu, .load(latest)]
        case "load": metrics = [.load(latest)]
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
        var blocks: [ReportBlock] = [.formatted([.bold(name), .italic(" · \(command == "cpu" ? "CPU" : command.capitalized) · 24h")])]
        if command == "load" {
            blocks.append(.heading(latest["timestamp"]?.string ?? "Time unavailable"))
            blocks.append(overview(metrics))
        }
        if metrics.contains(where: { $0.label == Metric.swap.label }) { blocks.append(.paragraph(swapLine())) }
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
