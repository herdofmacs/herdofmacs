import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct HealthReport {
    var values: [String: SQLValue] = [:]
    var warnings: [String] = []
    var critical: [String] = []
    /// Work, not a problem: shown, without an alert.
    var busy: [String] = []
    /// Shown, but not a problem yet.
    var notices: [String] = []
    var sections: [String] = []
    var temperatures: TemperatureSample?
    /// One line per problem, critical ones first: "🟠 Name · value · normal: range".
    var issues: [String] { critical.map { "🔴 \($0)" } + warnings.map { "🟠 \($0)" } + busy.map { "🔵 \($0)" } + notices.map { "🟡 \($0)" } }
    var status: String { !critical.isEmpty ? "CRITICAL" : !warnings.isEmpty ? "DEGRADED" : !busy.isEmpty ? "BUSY" : "HEALTHY" }
    var logLevel: LogLevel { !critical.isEmpty ? .ERR : (!warnings.isEmpty ? .WARN : .INFO) }
    var text: String {
        (["Health Check — \(status)"] + sections + critical.map { "CRITICAL: \($0)" } + warnings.map { "WARNING: \($0)" } + busy.map { "BUSY: \($0)" } + notices.map { "NOTICE: \($0)" }).joined(separator: "\n")
    }
}

struct HealthCollector {
    let runner: Running
    let settings: Settings
    var sensor: () throws -> TemperatureSample = { try TemperatureSample.read(everything: true) }
    var map = SensorMap.current
    /// Home directory for the Telegram key expiry check; nil skips it.
    var home: URL? = nil
    static let secrets = "Telegram secrets"
    /// Why the Telegram secrets cannot be read, or nil when they can. Only the health job sets it.
    var telegramProblem: () -> String? = { nil }
    /// Free disk space in GiB. Swap files share it.
    var diskFree: () -> Double? = {
        let values = try? FileManager.default.attributesOfFileSystem(forPath: "/")
        return (values?[.systemFreeSize] as? NSNumber).map { $0.doubleValue / 1073741824 }
    }

    // On some Macs powermetrics reports 100% cluster idle even while individual cores run.
    static func coreActivity(_ power: String) -> [String: SQLValue] {
        var cluster: String?
        var frequencies: [Substring: Double] = [:]
        var cores: [String: [(busy: Double, mhz: Double)]] = [:]
        for line in power.split(separator: "\n") {
            let fields = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
            guard let first = fields.first else { continue }
            if first.contains("-Cluster") {
                cluster = first.prefix(1).lowercased()
                continue
            }
            guard first == "CPU", fields.count >= 5, let cluster, ["e", "p"].contains(cluster) else { continue }
            let id = fields[1]
            if fields[2] == "frequency:" {
                frequencies[id] = Double(fields[3])
            } else if fields[2] == "idle", fields[3] == "residency:", fields[4].hasSuffix("%"),
                      let idle = Double(fields[4].dropLast()), (0...100).contains(idle),
                      let mhz = frequencies[id], mhz.isFinite, mhz >= 0 {
                cores[cluster, default: []].append((100 - idle, mhz))
            }
        }
        var values: [String: SQLValue] = [:]
        for (group, samples) in cores {
            let active = samples.reduce(0) { $0 + $1.busy }
            let weighted = samples.reduce(0) { $0 + $1.mhz * $1.busy }
            values["\(group)_cluster_idle_pct"] = .number(100 - active / Double(samples.count))
            values["\(group)_cluster_freq_mhz"] = .number(active > 0 ? (weighted / active).rounded() : 0)
        }
        return values
    }

    /// `previous` is the last stored check. A reading counts as a problem when it fails in two checks in a row.
    /// `hottest` holds each part's temperature in that check, because a core can be hot for a few seconds in ordinary use.
    func collect(now: Date = Date(), previous: Readings.Row? = nil, hottest: [SensorPart: Double] = [:]) -> HealthReport {
        var report = HealthReport()
        report.values["timestamp"] = .text(stamp(now))
        var missing: [(name: String, reason: String?)] = []
        func unavailable(_ name: String, _ reason: String? = nil) {
            if !missing.contains(where: { $0.name == name }) { missing.append((name, reason)) }
        }
        func command(_ reading: String, _ name: String, _ args: [String]) -> String {
            let tool = name == "sudo" ? URL(fileURLWithPath: args[1]).lastPathComponent : name
            // Name the exit status only: a tool's output does not belong in an alert.
            guard let result = try? runner.run(Invocation(executable: name, arguments: args, timeout: 20)) else {
                unavailable(reading, "\(tool) did not start"); return ""
            }
            guard result.succeeded else {
                unavailable(reading, result.timedOut ? "\(tool) took more than 20s" : "\(tool) exited with \(result.status)"); return ""
            }
            return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func field(_ key: String, _ pattern: String, _ text: String) -> Double? {
            let value = capture(pattern, in: text).flatMap(Double.init)
            report.values[key] = value.map(SQLValue.number) ?? .null
            return value
        }
        do {
            let sample = try sensor()
            report.values["cpu_die_temp_avg"] = .number(sample.cpu_die_avg)
            report.values["cpu_die_temp_max"] = .number(sample.cpu_die_max)
            report.temperatures = sample
            let parts = sample.parts(map)
            report.sections.append("Chip: average \(number(sample.cpu_die_avg))°C / hottest sensor \(number(sample.cpu_die_max))°C"
                + SensorPart.allCases.compactMap { part in part == .chip ? nil : parts[part]?.values.max().map { "\n\(part.rawValue): \(number($0))°C" } }.joined())
            for part in SensorPart.allCases {
                guard let limits = part.limits, let current = parts[part]?.values.max(), let last = hottest[part] else { continue }
                let issue = "\(part.rawValue) temperature · \(whole(current)) °C · normal: below \(limit(limits.degraded)), critical from \(limit(limits.critical))"
                if min(current, last) >= limits.critical { report.critical.append(issue) } else if min(current, last) >= limits.degraded { report.warnings.append(issue) }
            }
            // The hottest sensor passes 85 °C under ordinary load, so only the average warns there.
            if min(sample.cpu_die_max, hottest[.chip] ?? 0) >= 95 {
                report.critical.append("Chip temperature · \(whole(sample.cpu_die_max)) °C · normal: below 95")
            } else if sample.cpu_die_avg >= 85 {
                report.warnings.append("Chip average temperature · \(whole(sample.cpu_die_avg)) °C · normal: below 85")
            }
        } catch { unavailable("Chip temperature") }

        let power = command("Thermal pressure", "sudo", ["-n", "/usr/bin/powermetrics", "--samplers", "thermal,cpu_power,gpu_power", "-n", "1", "-i", "1000"])
        let pressure = capture(#"pressure level\s*:\s*(\w+)"#, in: power)?.lowercased()
        report.values["thermal_pressure"] = pressure.map(SQLValue.text) ?? .null
        switch pressure {
        case "nominal": break
        case "moderate": report.warnings.append("Thermal pressure · moderate · normal: nominal")
        case "heavy", "critical", "trapping", "sleeping": report.critical.append("Thermal pressure · \(pressure!) · normal: nominal")
        default: unavailable("Thermal pressure")
        }
        for (key, pattern) in [
            ("cpu_power_mw", #"^CPU Power:\s*([0-9.]+)"#), ("gpu_power_mw", #"^GPU Power:\s*([0-9.]+)"#),
            ("combined_power_mw", #"^Combined Power[^:]*:\s*([0-9.]+)"#),
            ("e_cluster_freq_mhz", #"E-Cluster HW active frequency:\s*([0-9.]+)"#),
            ("p_cluster_freq_mhz", #"P-Cluster HW active frequency:\s*([0-9.]+)"#),
            ("e_cluster_idle_pct", #"E-Cluster idle residency:\s*([0-9.]+)"#),
            ("p_cluster_idle_pct", #"P-Cluster idle residency:\s*([0-9.]+)"#)
        ] { _ = field(key, pattern, power) }
        report.values.merge(Self.coreActivity(power)) { _, perCore in perCore }
        report.sections.append(power)

        let snapshots = command("CPU usage", "top", ["-l", "2", "-s", "1", "-n", "5"])
        let top = snapshots.range(of: "Processes:", options: .backwards).map { String(snapshots[$0.lowerBound...]) } ?? snapshots
        _ = field("cpu_user_pct", #"CPU usage:\s*([0-9.]+)% user"#, top)
        _ = field("cpu_sys_pct", #"([0-9.]+)% sys"#, top)
        let idle = field("cpu_idle_pct", #"([0-9.]+)% idle"#, top)
        if idle == nil { unavailable("CPU usage") }
        report.sections.append(top)
        let memory = command("Memory size", "sysctl", ["-n", "hw.memsize"])
        report.values["memory_total_gb"] = Double(memory).map { .number(($0 / 1073741824).rounded(.down)) } ?? .null
        let vm = command("Memory", "vm_stat", [])
        for (key, label) in [("memory_free_pages", "free"), ("memory_active_pages", "active"), ("memory_compressed_pages", "stored in compressor")] {
            _ = field(key, "Pages \(label):\\s*([0-9]+)", vm)
        }
        let swapText = command("Swap", "sysctl", ["-n", "vm.swapusage"])
        let swap = field("swap_used_mb", #"used\s*=\s*([0-9.]+)M"#, swapText)
        if let used = swap.map({ $0 / 1024 }) {
            let degraded = settings.swapDegraded, critical = settings.swapCritical
            if used >= critical {
                report.critical.append("Swap · \(number(used)) GiB · normal: below \(limit(degraded)), critical from \(limit(critical))")
            } else if used >= degraded, let free = diskFree(), used + free < critical {
                report.critical.append("Swap · \(number(used)) GiB · normal: below \(limit(degraded)), critical because only \(number(free)) GiB of disk is free")
            } else if used >= degraded {
                report.warnings.append("Swap · \(number(used)) GiB · normal: below \(limit(degraded)), critical from \(limit(critical))")
            }
        } else { unavailable("Swap") }
        report.sections.append("Memory: \(memory) bytes\n\(vm)\nSwap: \(swapText)")

        let diskText = command("Disk SMART", "diskutil", ["info", "-plist", "disk0"])
        let disk = (try? PropertyListSerialization.propertyList(from: Data(diskText.utf8), format: nil)) as? [String: Any]
        let smart = disk?["SMARTStatus"] as? String
        report.values["disk_smart_status"] = smart.map(SQLValue.text) ?? .null
        if smart?.lowercased() == "failing" { report.critical.append("Disk SMART · failing · normal: verified") }
        else if smart == nil { unavailable("Disk SMART") }
        if let result = try? runner.run(Invocation(executable: "sudo", arguments: ["-n", "smartctl", "-a", "disk0"], timeout: 20)),
           let health = capture(#"^.*(?:overall.*health|smart.*result).*?(PASSED|FAILED)"#, in: result.output), health.uppercased() == "FAILED" {
            report.critical.append("smartctl · FAILED · normal: PASSED")
        }
        report.sections.append("Disk SMART: \(smart ?? "unavailable")")

        let cores = Double(command("Core count", "sysctl", ["-n", "hw.ncpu"]))
        report.values["cpu_cores"] = cores.map(SQLValue.number) ?? .null
        let load = command("Load average", "sysctl", ["-n", "vm.loadavg"])
        let loads = load.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "").split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        for (index, key) in ["load_avg_1", "load_avg_5", "load_avg_15"].enumerated() {
            report.values[key] = loads.indices.contains(index) ? .number(loads[index]) : .null
        }
        if loads.count < 3 { unavailable("Load average") }
        // Load alone jumps after a wake while the CPU is idle, and one busy sample is normal. Together they mean sustained work.
        else if let cores, cores > 0, let idle, 100 - idle >= 90, loads[2] >= cores {
            report.busy.append("CPU · \(number(100 - idle))% busy, 15-minute load \(number(loads[2])) · normal: below 90% or load below \(limit(cores))")
        }
        report.sections.append("Uptime: \(command("Uptime", "uptime", []))")

        let thermal = command("Thermal throttling", "pmset", ["-g", "therm"])
        let speed = capture(#"CPU_Speed_Limit\s*=\s*([0-9]+)"#, in: thermal).flatMap(Double.init)
        let throttled = speed.map { $0 < 100 } ?? false
        report.values["thermal_throttled"] = .number(throttled ? 1 : 0)
        if throttled { report.warnings.append("Thermal throttling · CPU speed limit \(number(speed!))% · normal: 100%") }
        if speed == nil && thermal.lowercased().contains("warning level") &&
            !thermal.lowercased().contains("no thermal warning") && !thermal.lowercased().contains("no performance warning") {
            report.warnings.append("Thermal warnings · recorded · normal: none")
        }
        let battery = command("Power source", "pmset", ["-g", "batt"])
        let source = battery.contains("AC Power") ? "AC" : (battery.contains("Battery Power") ? "Battery" : "Unknown")
        report.values["power_source"] = .text(source)
        if source == "Unknown" { unavailable("Power source") }
        report.values["battery_pct"] = .null
        report.values["battery_minutes"] = .null
        if source == "Battery", let percent = capture(#"InternalBattery.*?([0-9]+)%"#, in: battery).flatMap(Double.init) {
            report.values["battery_pct"] = .number(percent)
            // macOS gives no estimate for the first minutes on battery.
            if let hours = capture(#"InternalBattery.*discharging;\s*([0-9]+):[0-9]+ remaining"#, in: battery).flatMap(Double.init),
               let rest = capture(#"InternalBattery.*discharging;\s*[0-9]+:([0-9]+) remaining"#, in: battery).flatMap(Double.init) {
                let minutes = hours * 60 + rest
                report.values["battery_minutes"] = .number(minutes)
                let issue = "Battery · \(span(minutes * 60)) left (\(whole(percent))%) · normal: 1h or more, critical under 30m"
                if minutes < 30 { report.critical.append(issue) } else if minutes < 60 { report.warnings.append(issue) }
            }
        }
        report.sections.append("\(thermal)\n\(battery)")
        if settings.features?.prevent_sleep == true || settings.features?.restart_after_power_loss == true {
            let power = command("Power settings", "pmset", ["-g"])
            if !power.isEmpty, settings.features?.prevent_sleep == true {
                let sleep = capture(#"^\s*sleep\s+([0-9]+)"#, in: power)
                if sleep == nil { unavailable("System sleep") }
                else if sleep != "0" { report.warnings.append("System sleep · \(sleep!) · normal: 0, re-run herd install") }
            }
            if !power.isEmpty, settings.features?.restart_after_power_loss == true {
                let restart = capture(#"^\s*autorestart\s+([0-9]+)"#, in: power)
                if restart == nil { unavailable("Restart after power loss") }
                else if restart != "1" { report.warnings.append("Restart after power loss · \(restart!) · normal: 1, re-run herd install") }
            }
        }
        if let home, let warning = CredentialKey(home: home, settings: settings, runner: runner, now: now).warning() {
            report.warnings.append(warning)
        }
        if let problem = telegramProblem() { unavailable(Self.secrets, problem) }
        let recent = (previous?["epoch"]?.double).map { now.timeIntervalSince1970 - $0 <= 300 } ?? false
        for (name, reason) in missing {
            let issue = "\(name) · unavailable" + (reason.map { " · \($0)" } ?? "")
            // One failed reading is common right after a wake.
            if recent, Readings.problems(previous).contains(where: { $0.dropFirst(2).hasPrefix("\(name) · unavailable") }) { report.warnings.append(issue) }
            else { report.notices.append(issue + " · degraded if the next check fails too") }
        }
        report.values["overall_status"] = .text(report.status)
        report.values["issues"] = report.issues.isEmpty ? .null : .text(report.issues.joined(separator: "\n"))
        return report
    }
}

struct HealthCheck {
    let paths: Paths
    let collector: HealthCollector
    var messenger: Messaging? = nil
    var ntfySession = Ntfy.defaultSession
    func run(notify: Bool = true, now: Date = Date()) async throws -> HealthReport {
        let lock = try JobLock(paths.data.appendingPathComponent("healthcheck.lock"))
        defer { withExtendedLifetime(lock) {} }
        let database = try Database(paths.database)
        let report = collector.collect(now: now, previous: try database.lastDay(now: now).first,
                                       hottest: try database.sensorHistory(now: now, map: collector.map).hottest(at: now))
        try database.insertHealth(report.values)
        if let sample = report.temperatures { try database.insert(sample, at: now) }
        if notify, let topic = collector.settings.ntfy?.topic {
            let ntfy = Ntfy(topic: topic, stateFile: paths.data.appendingPathComponent("last_ntfy_push"), session: ntfySession)
            // A failed push must not stop the check or its alert; the next run retries.
            do { try await ntfy.pushIfDue(report.values, now: now) } catch { log("ntfy push failed", error: error) }
        }
        // A busy Mac is healthy: no alert when it gets busy, and only the heartbeat while it is.
        let level = report.status == "BUSY" ? "HEALTHY" : report.status
        let heartbeat = paths.data.appendingPathComponent("last_notification")
        // "epoch STATUS"; older files hold only the epoch.
        let saved = readText(heartbeat).split(whereSeparator: \.isWhitespace)
        let last = saved.first.flatMap { Double($0) } ?? 0
        let previous = saved.count > 1 ? String(saved[1]) : "HEALTHY"
        let urgent = report.critical + report.warnings
        // A locked key stays locked until someone is at the Mac, so it repeats as an outage of Tailscale does.
        let onlySecrets = !urgent.isEmpty && urgent.allSatisfy { $0.hasPrefix(HealthCollector.secrets) }
        let interval: TimeInterval = level == "HEALTHY" ? 21600 : onlySecrets ? Outage.interval : 300
        if notify && (previous != level || now.timeIntervalSince1970 - last >= interval) {
            let sender = try messenger ?? Telegram.notifier(paths, settings: collector.settings)
            let issues = Readings(try database.lastDay(now: now)).issues()
            let reply = BotReply(blocks: [.health(collector.settings.machineName, report.status, at: stamp(now))]
                + (issues.isEmpty ? [] : [.paragraph(issues.joined(separator: "\n"))]))
            if let outbox = sender as? OutboxMessenger { try outbox.save(reply, kind: "health " + report.status) } else { try await sender.send(reply) }
            try atomicWrite("\(Int64(now.timeIntervalSince1970)) \(level)\n", to: heartbeat)
        }
        if notify { try await tellLongBusy(report, database, now: now) }
        return report
    }
    static let longBusy: TimeInterval = 6 * 3600
    /// A stuck process looks the same as work; only the time tells them apart. One message for each busy period.
    private func tellLongBusy(_ report: HealthReport, _ database: Database, now: Date) async throws {
        let told = paths.data.appendingPathComponent("busy_alert")
        let lasted = Readings(try database.lastDay(now: now)).streak { Readings.problems($0).contains { $0.dropFirst(2).hasPrefix("CPU · ") } }
        if lasted == 0 { try? FileManager.default.removeItem(at: told) }
        guard !report.busy.isEmpty, lasted >= Self.longBusy, !FileManager.default.fileExists(atPath: told.path) else { return }
        let process: String
        do {
            // Only the name: arguments can hold secrets.
            let top = try collector.runner.output("ps", ["-Aceo", "pcpu=,comm=", "-r"]).split(separator: "\n").first?.split(separator: " ", maxSplits: 1) ?? []
            process = top.count == 2 ? "Uses the most CPU now: \(top[1].trimmingCharacters(in: .whitespaces)), \(top[0])% of one core." : "ps named no process."
        } catch { process = "Cannot tell which process uses the most CPU: \(error)" }
        let sender = try messenger ?? Telegram.notifier(paths, settings: collector.settings)
        try await sender.send(BotReply(blocks: [.health(collector.settings.machineName, report.status, at: stamp(now)),
            .paragraph("🔵 The CPU has been busy\(lasting(lasted)). If you started no long work, a process may be stuck.\n\(process)")]))
        try atomicWrite("\(Int64(now.timeIntervalSince1970))\n", to: told)
    }
}
