import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct HealthReport {
    var values: [String: SQLValue] = [:]
    var warnings: [String] = []
    var critical: [String] = []
    var sections: [String] = []
    var status: String { !critical.isEmpty ? "CRITICAL" : (!warnings.isEmpty ? "DEGRADED" : "HEALTHY") }
    var text: String {
        (["Health Check — \(status)"] + sections + critical.map { "CRITICAL: \($0)" } + warnings.map { "WARNING: \($0)" }).joined(separator: "\n")
    }
    mutating func threshold(_ name: String, value: Double?, warning: Double, critical: Double) {
        guard let value else { warnings.append("\(name) unavailable"); return }
        if value >= critical { self.critical.append("\(name): \(number(value))") }
        else if value >= warning { warnings.append("\(name): \(number(value))") }
    }
}

struct HealthCollector {
    let runner: Running
    let settings: Settings
    var sensor: () throws -> TemperatureSample = TemperatureSample.read
    /// Home directory for the Telegram key expiry check; nil skips it.
    var home: URL? = nil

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

    func collect(now: Date = Date()) -> HealthReport {
        var report = HealthReport()
        report.values["timestamp"] = .text(stamp(now))
        func command(_ name: String, _ args: [String]) -> String {
            do { return try runner.output(name, args, timeout: 20) }
            catch { report.warnings.append("\(name) unavailable"); return "" }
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
            report.sections.append("CPU die: avg \(number(sample.cpu_die_avg))°C / max \(number(sample.cpu_die_max))°C")
            report.threshold("CPU temperature (°C)", value: sample.cpu_die_max, warning: 85, critical: 95)
        } catch { report.warnings.append("Die temperature unavailable") }

        let power = command("sudo", ["-n", "/usr/bin/powermetrics", "--samplers", "thermal,cpu_power,gpu_power", "-n", "1", "-i", "1000"])
        let pressure = capture(#"pressure level\s*:\s*(\w+)"#, in: power)?.lowercased()
        report.values["thermal_pressure"] = pressure.map(SQLValue.text) ?? .null
        switch pressure {
        case "nominal": break
        case "moderate": report.warnings.append("Thermal pressure: moderate")
        case "heavy", "critical", "trapping", "sleeping": report.critical.append("Thermal pressure: \(pressure!)")
        default: report.warnings.append("Thermal pressure unavailable")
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

        let snapshots = command("top", ["-l", "2", "-s", "1", "-n", "5"])
        let top = snapshots.range(of: "Processes:", options: .backwards).map { String(snapshots[$0.lowerBound...]) } ?? snapshots
        _ = field("cpu_user_pct", #"CPU usage:\s*([0-9.]+)% user"#, top)
        _ = field("cpu_sys_pct", #"([0-9.]+)% sys"#, top)
        let idle = field("cpu_idle_pct", #"([0-9.]+)% idle"#, top)
        report.threshold("CPU busy percent", value: idle.map { 100 - $0 }, warning: 80, critical: 95)
        report.sections.append(top)
        let memory = command("sysctl", ["-n", "hw.memsize"])
        report.values["memory_total_gb"] = Double(memory).map { .number(($0 / 1073741824).rounded(.down)) } ?? .null
        let vm = command("vm_stat", [])
        for (key, label) in [("memory_free_pages", "free"), ("memory_active_pages", "active"), ("memory_compressed_pages", "stored in compressor")] {
            _ = field(key, "Pages \(label):\\s*([0-9]+)", vm)
        }
        let swapText = command("sysctl", ["-n", "vm.swapusage"])
        let swap = field("swap_used_mb", #"used\s*=\s*([0-9.]+)M"#, swapText)
        report.threshold("Swap (GiB)", value: swap.map { $0 / 1024 }, warning: 8, critical: 16)
        report.sections.append("Memory: \(memory) bytes\n\(vm)\nSwap: \(swapText)")

        let diskText = command("diskutil", ["info", "-plist", "disk0"])
        let disk = (try? PropertyListSerialization.propertyList(from: Data(diskText.utf8), format: nil)) as? [String: Any]
        let smart = disk?["SMARTStatus"] as? String
        report.values["disk_smart_status"] = smart.map(SQLValue.text) ?? .null
        if smart?.lowercased() == "failing" { report.critical.append("Disk SMART failing") }
        else if smart == nil { report.warnings.append("Disk SMART unavailable") }
        if let result = try? runner.run(Invocation(executable: "sudo", arguments: ["-n", "smartctl", "-a", "disk0"], timeout: 20)),
           let health = capture(#"^.*(?:overall.*health|smart.*result).*?(PASSED|FAILED)"#, in: result.output), health.uppercased() == "FAILED" {
            report.critical.append("smartctl reports FAILED")
        }
        report.sections.append("Disk SMART: \(smart ?? "unavailable")")

        let cores = Double(command("sysctl", ["-n", "hw.ncpu"]))
        report.values["cpu_cores"] = cores.map(SQLValue.number) ?? .null
        let load = command("sysctl", ["-n", "vm.loadavg"])
        let loads = load.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "").split(whereSeparator: \.isWhitespace).compactMap { Double($0) }
        for (index, key) in ["load_avg_1", "load_avg_5", "load_avg_15"].enumerated() {
            report.values[key] = loads.indices.contains(index) ? .number(loads[index]) : .null
        }
        if let cores, cores > 0 { report.threshold("Load average", value: loads.first, warning: cores, critical: cores * 2) }
        report.sections.append("Uptime: \(command("uptime", []))")

        let thermal = command("pmset", ["-g", "therm"])
        let speed = capture(#"CPU_Speed_Limit\s*=\s*([0-9]+)"#, in: thermal).flatMap(Double.init)
        let throttled = speed.map { $0 < 100 } ?? false
        report.values["thermal_throttled"] = .number(throttled ? 1 : 0)
        if throttled { report.warnings.append("Thermal throttling: CPU speed limit \(number(speed!))%") }
        if speed == nil && thermal.lowercased().contains("warning level") &&
            !thermal.lowercased().contains("no thermal warning") && !thermal.lowercased().contains("no performance warning") {
            report.warnings.append("Thermal warnings recorded")
        }
        let battery = command("pmset", ["-g", "batt"])
        let source = battery.contains("AC Power") ? "AC" : (battery.contains("Battery Power") ? "Battery" : "Unknown")
        report.values["power_source"] = .text(source)
        if source != "AC" { report.warnings.append("Power source: \(source)") }
        report.sections.append("\(thermal)\n\(battery)")
        if settings.features?.prevent_sleep == true || settings.features?.restart_after_power_loss == true {
            let power = command("pmset", ["-g"])
            if settings.features?.prevent_sleep == true {
                let sleep = capture(#"^\s*sleep\s+([0-9]+)"#, in: power)
                if sleep != "0" { report.warnings.append("System sleep is \(sleep ?? "unknown"); expected 0. Re-run herd install.") }
            }
            if settings.features?.restart_after_power_loss == true {
                let restart = capture(#"^\s*autorestart\s+([0-9]+)"#, in: power)
                if restart != "1" { report.warnings.append("Restart after power loss is \(restart ?? "unknown"); expected 1. Re-run herd install.") }
            }
        }
        if let home, let warning = CredentialKey(home: home, settings: settings, runner: runner, now: now).warning() {
            report.warnings.append(warning)
        }
        report.values["overall_status"] = .text(report.status)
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
        let report = collector.collect(now: now)
        try Database(paths.database).insertHealth(report.values)
        if notify, let topic = collector.settings.ntfy?.topic {
            let ntfy = Ntfy(topic: topic, stateFile: paths.data.appendingPathComponent("last_ntfy_push"), session: ntfySession)
            // A failed push must not stop the check or its alert; the next run retries.
            do { try await ntfy.pushIfDue(report.values, now: now) } catch { log("ntfy push failed: \(error)") }
        }
        let heartbeat = paths.data.appendingPathComponent("last_notification")
        // "epoch STATUS"; older files hold only the epoch.
        let saved = readText(heartbeat).split(whereSeparator: \.isWhitespace)
        let last = saved.first.flatMap { Double($0) } ?? 0
        let previous = saved.count > 1 ? String(saved[1]) : "HEALTHY"
        let interval: TimeInterval = report.status == "HEALTHY" ? 21600 : 300
        if notify && (previous != report.status || now.timeIntervalSince1970 - last >= interval) {
            let sender = try messenger ?? Telegram.notifier(paths, settings: collector.settings)
            let issues = report.critical + report.warnings
            try await sender.send("\(collector.settings.machineName) Health Check · \(report.status)\n\(stamp(now))\n" + (issues.isEmpty ? "All systems normal." : issues.joined(separator: "\n")))
            try atomicWrite("\(Int64(now.timeIntervalSince1970)) \(report.status)\n", to: heartbeat)
        }
        return report
    }
}
