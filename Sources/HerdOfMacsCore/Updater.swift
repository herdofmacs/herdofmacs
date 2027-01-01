import Foundation
import CProcess

struct UpdateSummary {
    struct Update: Equatable { let name, from, to: String }
    let text: String
    let ok: Int
    let failed: [String]
    let updates: [Update]
    /// One entry for each failed step, or the last output when topgrade itself stopped.
    let errors: [String]
    var updated: [String] { updates.map { "\($0.name) \($0.from) -> \($0.to)" } }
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
        let output = lines.prefix(start ?? lines.count).filter { !$0.hasPrefix("DEBUG ") }
        var found: [Update] = []
        for (index, line) in output.enumerated() {
            if let update = Self.update(line, after: index > 0 ? output[index - 1] : ""), !found.contains(update) { found.append(update) }
        }
        updates = found
        errors = start == nil ? [output.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }.suffix(5).map { String($0.prefix(300)) }.joined(separator: "\n")]
            : Self.errors(output, failed: failed)
    }
    private static func groups(_ pattern: String, _ line: String) -> [String]? {
        guard let match = try? NSRegularExpression(pattern: pattern).firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: line).map { String(line[$0]) } }
    }
    private static func update(_ line: String, after previous: String) -> Update? {
        // Homebrew's and mise's lists, for example "lz4  1.11.1  -> 1.12.0". Homebrew may add the tap to the name.
        if let part = groups(#"^\s*(?:[\w.-]+/[\w.-]+/)?([\w@./+-]+)\s+(v?\d\S*)\s+(?:->|→)\s+(v?\d\S*)\s*$"#, line) { return Update(name: part[0], from: part[1], to: part[2]) }
        // Homebrew names each package above its versions.
        if let name = groups(#"^==> Upgrading (\S+)$"#, previous), let part = groups(#"^\s+(\S+) -> (\S+)\s*$"#, line) {
            return Update(name: name[0], from: part[0], to: part[1])
        }
        if let part = groups(#"Plugin "([^"]+)" updated from (\S+) to (\S+)"#, line) { return Update(name: part[0], from: part[1], to: part[2]) }
        if let part = groups(#"^Successfully updated from (\S+) to version (\S+)"#, line) { return Update(name: "Claude Code", from: part[0], to: part[1]) }
        if let part = groups(#"updated - rustc (\S+) .*\(from rustc (\S+)"#, line) { return Update(name: "Rust", from: part[1], to: part[0]) }
        return nil
    }
    private static func errors(_ output: [String], failed: [String]) -> [String] {
        // topgrade ends a failed step's output with "   0: Command failed: ...". Steps and summary have the same order.
        let steps = output.split { $0.range(of: #"^―― .* ――$"#, options: .regularExpression) != nil }.filter { $0.contains { $0.hasPrefix("   0: ") } }
        guard steps.count == failed.count else { return failed.map { "\($0): failed. The attached log has the reason." } }
        return zip(failed, steps).map { name, lines in
            let reason = lines.lazy.compactMap { groups(#"^(?:\w+ )?(?:ERROR|[Ee]rror:) +(.+)$"#, $0)?.first }.first ?? lines.first { $0.hasPrefix("   0: ") } ?? ""
            return "\(name): \(reason.trimmingCharacters(in: .whitespaces).prefix(300))"
        }
    }
    func status(_ result: ProcessResult) -> String {
        if result.timedOut || result.status == 124 || result.status == 137 { return "TIMEOUT" }
        if result.status == 130 || result.status == 143 { return "INTERRUPTED" }
        if text.isEmpty { return "ERROR" }
        return result.succeeded && failed.isEmpty ? "OK" : "FAILED"
    }
}

struct Updater {
    /// The update did not start, so nothing changed. The text says what to do first.
    struct Refusal: Error, CustomStringConvertible { let description: String }
    let paths: Paths
    let settings: Settings
    let runner: Running
    let messenger: Messaging
    var desktopApps: () -> [DesktopApp] = { [] }
    /// Throws when this version cannot read its token or reach Telegram.
    var telegramWorks: () async throws -> Void = {}
    /// Why the Telegram secrets cannot be read, or nil when they can or Telegram is off.
    var telegramProblem: () -> String? = { nil }
    /// Seconds a new version must work without a break, longer than launchd's 10-second restart delay.
    var settle = 12.0
    /// Seconds a new version gets to start working.
    var limit = 120.0
    var interval = 1.0
    static func running(_ paths: Paths) -> Bool {
        if JobLock.isHeld(paths.data.appendingPathComponent("update.lock")) { return true }
        // During migration an older shell updater may still own update.pid.
        let text = readText(paths.data.appendingPathComponent("update.pid")).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let pid = Int32(text), pid > 0,
              let command = try? ProcessRunner().output("ps", ["-p", String(pid), "-o", "command="]) else { return false }
        return command.range(of: #"herd-update|update\.sh|herd\s+(run\s+)?update"#, options: .regularExpression) != nil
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
        if !dryRun {
            var reason: String?
            if messenger is OutboxMessenger {
                reason = """
                    Skipped the update: the GPG key is locked, so HerdOfMacs could not restart after it.
                    To unlock the key, run \(Credentials.unlockCommand) in a terminal on this Mac. Then send /run_update.
                    """
            }
            var blocked = false
            if reason == nil && paths.app != nil {
                do { blocked = try AppManagement(paths: paths, runner: runner).blocksUpdate() } catch { log("App Management check failed", error: error) }
            }
            if blocked {
                reason = """
                    Skipped the update: App Management is off, so Homebrew cannot replace apps.
                    To turn it on, run herd check permissions on this Mac and turn on HerdOfMacs in System Settings. Then send /run_update.
                    Or run herd run update over SSH.
                    """
            }
            if let reason {
                try atomicWrite(reason + "\n", to: logFile)
                try database.query("UPDATE update_runs SET finished_at=?,status='SKIPPED' WHERE id=?", [.text(stamp()), id])
                completed = true
                log(reason, level: .WARN)
                try await messenger.send(BotReply(blocks: [Self.title("⚪ Update skipped", settings.machineName), .paragraph(reason)]))
                return 1
            }
        }
        do {
            try await messenger.send(BotReply(blocks: [Self.title(dryRun ? "▶️ Dry run of the update started" : "▶️ Update started", settings.machineName),
                                                       .paragraph("Looking for new versions of your tools and apps. A report follows when this finishes. See /update_log for progress.")]))
        } catch { log("Cannot announce the update", error: error) }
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
        // A job writes one line, when the update ends.
        if JobLog.current == nil { log("\(warning)Starting topgrade; log: \(logFile.path)") }
        let menu = dryRun || paths.app == nil ? nil : menuApp()
        // switchApp restarts the menu bar app together with the jobs.
        let desktops = dryRun ? [] : desktopApps().filter { $0.identifier != menu?.identifier }.map { ($0, $0.version()) }
        if !dryRun { try saveApp() }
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
                        restarted.append("\(item.label ?? item.command ?? "A job") was not restarted: its check in config.yaml failed"); status = "FAILED"; continue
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
            do {
                selfUpdate = try await switchApp(from: appVersion, menu: menu, logFile: logFile)
                if let menu { restarted.append(menu.name) }
            } catch { selfUpdate = "\(error)"; status = "FAILED" }
        } else if !dryRun && paths.app == nil && settings.update?.self_update == true {
            do { selfUpdate = try updateCheckout(logFile: logFile) }
            catch { selfUpdate = "self-update failed: \(error)\nTo retry, run git pull and make install in \(paths.repository.path)"; status = "FAILED" }
        }
        let duration = Date().timeIntervalSince(started)
        try database.query("""
        UPDATE update_runs SET finished_at=?,duration_s=?,status=?,exit_code=?,ok_steps=?,failed_steps=?,upgraded=?,restarted=? WHERE id=?
        """, [.text(stamp()), .number(duration), .text(status), .number(Double(result.status)), .number(Double(summary.ok)),
               .text(summary.failed.joined(separator: ", ")), .text(summary.updated.joined(separator: "\n")), .text(restarted.joined(separator: ", ")), id])
        completed = true
        // Before the report, which can fail to send.
        var fields: [String: Any] = ["status": status, "exit_code": Int(result.status), "duration_s": Int(duration), "dry_run": dryRun, "ok_steps": summary.ok,
                                     "failed_steps": summary.failed, "updated": summary.updated, "restarted": restarted, "output": logFile.path]
        if !selfUpdate.isEmpty { fields["self_update"] = selfUpdate }
        if !warning.isEmpty { fields["warning"] = warning.trimmingCharacters(in: .newlines) }
        logResult("Update finished", level: status == "OK" ? .INFO : .ERR, fields, terminal: "Update status=\(status) exit=\(result.status)")
        try await messenger.send(Self.report(name: settings.machineName, status: status, dryRun: dryRun, seconds: duration, summary: summary, restarted: restarted,
                                             notes: [selfUpdate, warning.trimmingCharacters(in: .newlines)].filter { !$0.isEmpty }))
        if status != "OK" { try await messenger.document(logFile, caption: "topgrade log, \(stamp(started))") }
        let logs = try FileManager.default.contentsOfDirectory(at: logDir, includingPropertiesForKeys: [.contentModificationDateKey])
            .filter { $0.lastPathComponent.hasPrefix("topgrade-") && $0.pathExtension == "log" }
            .sorted { (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast >
                (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? .distantPast) ?? .distantPast }
        for file in logs.dropFirst(20) { try FileManager.default.removeItem(at: file) }
        return status == "OK" ? 0 : (result.status == 0 ? 1 : result.status)
    }

    static func title(_ text: String, _ name: String) -> ReportBlock { .formatted([.text("\(text) · "), .bold(name)]) }
    /// What an update did, in the style of /status: the outcome, then errors, new versions and restarts.
    static func report(name: String, status: String, dryRun: Bool, seconds: Double, summary: UpdateSummary, restarted: [String], notes: [String]) -> BotReply {
        func count(_ number: Int, _ noun: String) -> String { "\(number) \(noun)\(number == 1 ? "" : "s")" }
        let run = dryRun ? "Dry run" : "Update"
        let outcome: String
        switch status {
        case "OK": outcome = "🟢 \(run) finished"
        case "FAILED": outcome = "🟠 \(run) finished with errors"
        case "TIMEOUT": outcome = "🔴 \(run) timed out"
        case "INTERRUPTED": outcome = "🔴 \(run) was interrupted"
        default: outcome = "🔴 \(run) failed"
        }
        let time = PowerEvents.duration(seconds), updates = summary.updates
        let steps = "\(count(summary.ok, "step")) succeeded" + (summary.failed.isEmpty ? "" : " and \(summary.failed.count) failed")
        let versions = updates.isEmpty ? "No new versions reported." : "\(count(updates.count, "new version")) installed."
        var blocks = [title(outcome, name), .paragraph(summary.text.isEmpty ? "It stopped after \(time)." : "\(versions) \(steps) in \(time).")]
        let isError = { (text: String) in text.contains("failed") }
        let errors = (summary.errors + restarted.filter(isError) + notes.filter(isError)).filter { !$0.isEmpty }
        if !errors.isEmpty { blocks += [.heading("Errors"), .paragraph(errors.map { "• \($0)" }.joined(separator: "\n"))] }
        // The notes say themselves how to finish.
        if !summary.errors.isEmpty { blocks.append(.paragraph(dryRun ? "To retry, run herd run update --dry-run on this Mac." : "To retry, send /run_update or run herd run update on this Mac.")) }
        if restarted.contains(where: isError) { blocks.append(.paragraph("Quit and open the listed apps, or restart the listed jobs, to use their new versions.")) }
        if !updates.isEmpty {
            blocks += [.heading("Installed"), .table([["Name", "Version"]] + updates.prefix(30).map { [$0.name, "\($0.from) → \($0.to)"] })]
            if updates.count > 30 { blocks.append(.paragraph("and \(updates.count - 30) more")) }
        }
        let reopened = restarted.filter { !isError($0) }
        if !reopened.isEmpty { blocks += [.heading("Restarted"), .paragraph(reopened.joined(separator: "\n"))] }
        return BotReply(blocks: blocks + notes.filter { !isError($0) }.map { .paragraph($0) })
    }

    /// Updates only HerdOfMacs, for the "Update and restart" button.
    func updateApp(poll: Double = 5) async throws -> String {
        guard paths.app != nil else { throw VitalsError("Only HerdOfMacs.app updates through Homebrew. In a checkout, run git pull and make install.") }
        let file = paths.data.appendingPathComponent("update.lock"), deadline = Date().addingTimeInterval(settings.updateTimeout)
        while JobLock.isHeld(file) {
            guard Date() < deadline, mv_cancelled() == 0 else { throw VitalsError("Another update is still running. Try again when it finishes.") }
            try await Task.sleep(nanoseconds: UInt64(poll * 1e9))
        }
        let lock = try JobLock(file)
        defer { withExtendedLifetime(lock) {} }
        // The new version's installer reads them too, but only after Homebrew has replaced the app.
        if let problem = telegramProblem() { throw Refusal(description: """
            HerdOfMacs was not updated, because it cannot read the Telegram secrets: \(problem.replacingOccurrences(of: Credentials.unlockHint, with: "")).
            Run this in a terminal on this Mac: \(Credentials.unlockCommand)
            Then click "Update and restart" again.
            """) }
        let menu = menuApp(), before = paths.installedAppVersion
        do {
            _ = try runner.output("brew", ["update"], timeout: 600)
            try saveApp()
            let install = Result { try runner.output("brew", ["upgrade", "--cask", "herdofmacs"], timeout: 1800) }
            if paths.installedAppVersion == before { _ = try install.get() }
        } catch {
            throw VitalsError("""
                HerdOfMacs was not updated: \(error)
                To retry, run this in a terminal on this Mac: herd run update --app
                If macOS blocked the change, run herd check permissions first.
                """)
        }
        guard paths.installedAppVersion != before else {
            return "Homebrew has no newer version of HerdOfMacs than \(before ?? "this one")."
        }
        do {
            let result = try await switchApp(from: before, menu: menu, logFile: nil)
            // Elsewhere the bot says which version it runs after its restart.
            if settings.telegramRole == .notifier {
                do { try await messenger.send(BotReply(blocks: [Self.title("🟢 HerdOfMacs \(paths.installedAppVersion ?? "") is running", settings.machineName)])) }
                catch { log("Cannot report the update", error: error) }
            }
            return result
        } catch {
            // The window that asked for this update has closed by now. Without Telegram, the error itself reaches the same log.
            guard !(messenger is ConsoleMessenger) else { throw error }
            do {
                try await messenger.send(BotReply(blocks: [Self.title("🟠 Update finished with errors", settings.machineName),
                                                           .heading("Errors"), .paragraph("• \(error)")]))
            } catch { log("Cannot report the failed update", error: error) }
            throw error
        }
    }
    /// Why another `herd` stopped: its output from the last line that starts with its name.
    static func reason(_ output: String) -> String? {
        let parts = ("\n" + output).components(separatedBy: "\nherd: ")
        return parts.count > 1 ? parts.last?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
    }
    func reinstall(_ program: URL, logFile: URL?) throws -> String {
        let install = try runner.run(Invocation(executable: program.path, arguments: ["install", "--from-update"],
                                                directory: paths.repository, timeout: 180, logFile: logFile))
        guard install.succeeded else {
            throw VitalsError("installation failed: \(Self.reason(install.output) ?? "herd install exited \(install.status)")")
        }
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
        guard build.succeeded else { throw VitalsError("the build failed") }
        _ = try reinstall(paths.program, logFile: logFile)
        return "herdofmacs: \(before.prefix(8)) -> \(after.prefix(8)), reinstalled"
    }
}
