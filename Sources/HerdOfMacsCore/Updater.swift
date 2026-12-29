import Foundation
import CProcess

struct UpdateSummary {
    let text: String
    let ok: Int
    let failed: [String]
    let upgraded: [String]
    static func clean(_ text: String) -> String {
        text.replacingOccurrences(of: #"\x1b\[[0-9;?]*[A-Za-z]|\\x1b\[[0-9;]*m"#, with: "", options: .regularExpression)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0.split(separator: "\r", omittingEmptySubsequences: true).last ?? "") }.joined(separator: "\n")
    }
    init(_ output: String) {
        let lines = Self.clean(output).components(separatedBy: "\n")
        let start = lines.lastIndex { $0.range(of: #"^―― .* - Summary ――$"#, options: .regularExpression) != nil }
        let summary = start.map { Array(lines.dropFirst($0 + 1)) } ?? []
        text = summary.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        ok = summary.filter { $0.hasSuffix(": OK") }.count
        failed = summary.filter { $0.hasSuffix(": FAILED") }.map { String($0.dropLast(8)) }
        var seen = Set<String>()
        upgraded = lines.filter { $0.range(of: #"^[\w@./+-]+ \S+ -> \S+$"#, options: .regularExpression) != nil && seen.insert($0).inserted }
    }
    func status(_ result: ProcessResult) -> String {
        if result.timedOut || result.status == 124 || result.status == 137 { return "TIMEOUT" }
        if result.status == 130 || result.status == 143 { return "INTERRUPTED" }
        if text.isEmpty { return "ERROR" }
        return result.succeeded && failed.isEmpty ? "OK" : "FAILED"
    }
}

struct Updater {
    let paths: Paths
    let settings: Settings
    let runner: Running
    let messenger: Messaging
    var desktopApps: () -> [DesktopApp] = { [] }
    static func running(_ paths: Paths) -> Bool {
        if JobLock.isHeld(paths.data.appendingPathComponent("update.lock")) { return true }
        // During migration an older shell updater may still own update.pid.
        let text = readText(paths.data.appendingPathComponent("update.pid")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(text), pid > 0,
              let command = try? ProcessRunner().output("ps", ["-p", String(pid), "-o", "command="]) else { return false }
        return command.range(of: #"herd-update|update\.sh|herd\s+update"#, options: .regularExpression) != nil
    }

    func run(dryRun: Bool = false) async throws -> Int32 {
        let lock = try JobLock(paths.data.appendingPathComponent("update.lock"))
        defer { withExtendedLifetime(lock) {} }
        let pidFile = paths.data.appendingPathComponent("update.pid")
        try atomicWrite("\(ProcessInfo.processInfo.processIdentifier)\n", to: pidFile)
        defer { try? FileManager.default.removeItem(at: pidFile) }
        let database = try Database(paths.database)
        try database.query("UPDATE update_runs SET status='INTERRUPTED' WHERE status='RUNNING'")
        let started = Date()
        let logDir = paths.data.appendingPathComponent("update-logs")
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logFile = logDir.appendingPathComponent("topgrade-\(Int64(started.timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).log")
        try database.query("INSERT INTO update_runs (started_at,status,log_path,dry_run) VALUES (?,'RUNNING',?,?)", [.text(stamp(started)), .text(logFile.path), .number(dryRun ? 1 : 0)])
        let id = SQLValue.number(Double(database.lastID))
        var completed = false
        defer {
            if !completed { _ = try? database.query("UPDATE update_runs SET status='ERROR',finished_at=? WHERE id=?", [.text(stamp()), id]) }
        }
        if !dryRun && paths.app != nil {
            var blocked = false
            do { blocked = try AppManagement(paths: paths, runner: runner).blocksUpdate() } catch { log("App Management check failed: \(error)") }
            if blocked {
                let reason = """
                    Skipped the update: App Management is off, so Homebrew cannot replace apps.
                    To turn it on, run herd permissions on this Mac and turn on HerdOfMacs in System Settings. Then send /update.
                    Or run herd update over SSH.
                    """
                try atomicWrite(reason + "\n", to: logFile)
                try database.query("UPDATE update_runs SET finished_at=?,status='SKIPPED' WHERE id=?", [.text(stamp()), id])
                completed = true
                log(reason)
                try await messenger.send("\(settings.machineName) Update — SKIPPED\n\(reason)")
                return 1
            }
        }
        let restarts = settings.update?.restart ?? []
        let before = restarts.map { item -> String? in
            guard let check = item.check, !check.isEmpty else { return nil }
            return try? runner.output("/bin/bash", ["-c", check], directory: paths.home)
        }
        let config = ProcessInfo.processInfo.environment["HERDOFMACS_TOPGRADE_CONFIG"] ?? paths.repository.appendingPathComponent("topgrade.toml").path
        var args = ["--config", config, "--no-tmux", "--no-ask-retry", "--notify-end", "never", "--log-filter", "warn,topgrade::runner=debug", "--yes"]
        if let tools = settings.update?.tools, !tools.isEmpty { args += ["--only"] + tools }
        if dryRun { args += ["--dry-run"] }
        let warning = settings.marketplaceWarning.map { "Warning: \($0)\n" } ?? ""
        if !warning.isEmpty { log(warning.trimmingCharacters(in: .newlines)) }
        log("Starting topgrade; log: \(logFile.path)")
        let desktops = dryRun ? [] : desktopApps().map { ($0, $0.version()) }
        let appVersion = paths.installedAppVersion
        let result = try runner.run(Invocation(executable: "topgrade", arguments: args, directory: paths.home, timeout: settings.updateTimeout, logFile: logFile))
        let summary = UpdateSummary(result.output)
        try atomicWrite(warning + UpdateSummary.clean(result.output), to: logFile)
        var status = summary.status(result)
        var restarted: [String] = []
        if status == "OK" {
            for (app, version) in desktops {
                do {
                    if try await app.restartIfChanged(from: version) { restarted.append(app.name) }
                } catch {
                    restarted.append("\(app.name) (restart failed: \(error))")
                    status = "FAILED"
                }
            }
        }
        if !dryRun && ["OK", "FAILED"].contains(status) {
            for (index, item) in restarts.enumerated() {
                if let check = item.check, !check.isEmpty {
                    guard let after = try? runner.output("/bin/bash", ["-c", check], directory: paths.home), let old = before[index] else {
                        restarted.append("version check failed"); status = "FAILED"; continue
                    }
                    if after == old { continue }
                }
                let invocation: Invocation
                let name: String
                if let command = item.command, !command.isEmpty {
                    name = command; invocation = Invocation(executable: "/bin/bash", arguments: ["-c", command], directory: paths.home, logFile: logFile)
                } else if let label = item.label, !label.isEmpty {
                    name = label; invocation = Invocation(executable: "launchctl", arguments: ["kickstart", "-k", "gui/\(getuid())/\(label)"], logFile: logFile)
                } else { continue }
                if let result = try? runner.run(invocation), result.succeeded { restarted.append(name) }
                else { restarted.append("\(name) (restart failed)"); status = "FAILED" }
            }
        }
        var selfUpdate = ""
        if !dryRun && paths.app != nil && paths.installedAppVersion != appVersion {
            // Homebrew replaced the app; its jobs still run the old program.
            do { selfUpdate = try reinstall(paths.program, logFile: logFile) }
            catch { selfUpdate = "restarting herdofmacs failed: \(error)"; status = "FAILED" }
        } else if !dryRun && paths.app == nil && settings.update?.self_update == true {
            do { selfUpdate = try updateCheckout(logFile: logFile) }
            catch { selfUpdate = "self-update failed: \(error)"; status = "FAILED" }
        }
        let duration = Date().timeIntervalSince(started)
        try database.query("""
        UPDATE update_runs SET finished_at=?,duration_s=?,status=?,exit_code=?,ok_steps=?,failed_steps=?,upgraded=?,restarted=? WHERE id=?
        """, [.text(stamp()), .number(duration), .text(status), .number(Double(result.status)), .number(Double(summary.ok)),
               .text(summary.failed.joined(separator: ", ")), .text(summary.upgraded.joined(separator: "\n")), .text(restarted.joined(separator: ", ")), id])
        completed = true
        let message = "\(settings.machineName) Update — \(status)\(dryRun ? " (dry run)" : "")\n\(stamp(started)) · \(number(duration / 60)) min\nSteps: \(summary.ok) OK, \(summary.failed.count) failed\n" +
            summary.upgraded.prefix(30).joined(separator: "\n") + "\nRestarted: \(restarted.joined(separator: ", "))\n\(selfUpdate)\n" + String(summary.text.suffix(2000))
        try await messenger.send(message + (warning.isEmpty ? "" : "\n" + warning))
        if status != "OK" { try await messenger.document(logFile, caption: "topgrade log, \(stamp(started))") }
        let logs = try FileManager.default.contentsOfDirectory(at: logDir, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.lastPathComponent.hasPrefix("topgrade-") && $0.pathExtension == "log" }
            .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast >
                (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast }
        for file in logs.dropFirst(20) { try FileManager.default.removeItem(at: file) }
        log("Update status=\(status) exit=\(result.status)")
        return status == "OK" ? 0 : (result.status == 0 ? 1 : result.status)
    }

    /// Upgrades only HerdOfMacs, for the "Update and restart" button.
    func upgradeApp(poll: Double = 5) async throws -> String {
        guard paths.app != nil else { throw VitalsError("Only HerdOfMacs.app upgrades through Homebrew. In a checkout, run git pull and make install.") }
        let file = paths.data.appendingPathComponent("update.lock"), deadline = Date().addingTimeInterval(settings.updateTimeout)
        while JobLock.isHeld(file) {
            guard Date() < deadline, mv_cancelled() == 0 else { throw VitalsError("Another update is still running. Try again when it finishes.") }
            try await Task.sleep(nanoseconds: UInt64(poll * 1e9))
        }
        let lock = try JobLock(file)
        defer { withExtendedLifetime(lock) {} }
        let menuApp = desktopApps().filter { $0.identifier == "\(Paths.label).app" }.map { ($0, $0.version()) }
        let before = paths.installedAppVersion
        _ = try runner.output("brew", ["update"], timeout: 600)
        _ = try runner.output("brew", ["upgrade", "--cask", "herdofmacs"], timeout: 1800)
        guard paths.installedAppVersion != before else { return "Homebrew has no newer version of HerdOfMacs than \(before ?? "this one")." }
        let result = try reinstall(paths.program, logFile: nil)
        for (app, version) in menuApp { _ = try await app.restartIfChanged(from: version) }
        return result
    }
    func reinstall(_ program: URL, logFile: URL?) throws -> String {
        let install = try runner.run(Invocation(executable: program.path, arguments: ["install", "--from-update"],
                                                directory: paths.repository, timeout: 180, logFile: logFile))
        guard install.succeeded else { throw VitalsError("installation failed; see update log") }
        return "herdofmacs: \(paths.installedAppVersion.map { "now \($0), " } ?? "")reinstalled"
    }

    func updateCheckout(logFile: URL) throws -> String {
        func git(_ arguments: [String]) throws -> String { try runner.output("git", arguments, directory: paths.repository, timeout: 120) }
        guard try git(["status", "--porcelain"]).isEmpty else { return "Self-update skipped: local changes" }
        let branch = try git(["symbolic-ref", "--short", "HEAD"])
        let defaultBranch = (try? git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"])) ?? "origin/main"
        guard branch == defaultBranch.replacingOccurrences(of: "origin/", with: "") else { return "Self-update skipped: not on default branch" }
        let before = try git(["rev-parse", "HEAD"])
        _ = try git(["pull", "--ff-only", "--quiet"])
        let after = try git(["rev-parse", "HEAD"])
        guard before != after else { return "" }
        let build = try runner.run(Invocation(executable: "make", arguments: ["build"], directory: paths.repository, timeout: 600, logFile: logFile))
        guard build.succeeded else { throw VitalsError("build failed; see update log") }
        _ = try reinstall(paths.program, logFile: logFile)
        return "herdofmacs: \(before.prefix(8)) -> \(after.prefix(8)), reinstalled"
    }
}
