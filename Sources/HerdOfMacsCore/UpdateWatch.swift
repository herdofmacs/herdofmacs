import Foundation
import CProcess

/// Checks a new HerdOfMacs.app from the old version's process, which stays in memory during the
/// update, and puts the old version back when the new one does not work.
extension Updater {
    private struct CheckFailure: Error { let text: String; var needsTelegram = false }
    /// Without the .app suffix, so macOS never lists or opens the copy as a second HerdOfMacs.
    private var savedApp: URL { paths.data.appendingPathComponent("previous-app") }

    /// Homebrew deletes its own copy of the old version during an update.
    func saveApp() throws { try saveApp(to: savedApp) }
    func saveApp(to savedApp: URL) throws {
        guard let app = paths.app else { return }
        let fm = FileManager.default, copy = savedApp.appendingPathExtension("new")
        // An older copy must never stand in for the version that runs now.
        for old in [copy, savedApp] where fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
        try fm.createDirectory(at: paths.data, withIntermediateDirectories: true)
        try fm.copyItem(at: app, to: copy)
        // Homebrew's download mark makes macOS hold a copied app until someone approves it on the screen.
        // This copy is the version that already runs here.
        _ = try runner.output("/usr/bin/xattr", ["-dr", "com.apple.quarantine", copy.path])
        try fm.moveItem(at: copy, to: savedApp)
    }
    private func restoreApp() throws {
        guard let app = paths.app else { return }
        let fm = FileManager.default, folder = app.deletingLastPathComponent()
        guard fm.fileExists(atPath: savedApp.path) else { throw VitalsError("there is no saved copy") }
        // Copy first, so that only two renames separate one complete app from the other.
        let copy = folder.appendingPathComponent(".herdofmacs-restore"), failed = folder.appendingPathComponent(".herdofmacs-failed")
        for old in [copy, failed] where fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
        defer { try? fm.removeItem(at: copy) }
        try fm.copyItem(at: savedApp, to: copy)
        let replaces = fm.fileExists(atPath: app.path)
        if replaces { try fm.moveItem(at: app, to: failed) }
        do { try fm.moveItem(at: copy, to: app) } catch {
            if replaces { try fm.moveItem(at: failed, to: app) }
            throw error
        }
        try? fm.removeItem(at: failed)
    }

    /// Moves the jobs and the menu bar app to the version Homebrew installed. Throws when that version
    /// did not pass its checks, with a text that says which version runs now.
    func switchApp(from old: String?, menu: DesktopApp?, logFile: URL?) async throws -> String {
        let new = paths.installedAppVersion, name = "HerdOfMacs \(new ?? "update")", previous = old ?? "the previous version"
        // The installer leaves the update job alone, so a Mac that never loaded it must not fail for that.
        let jobs = Installer(paths: paths, settings: settings, runner: runner).jobs.filter {
            $0 == "update" ? loaded($0) != nil : $0 != "bot" || settings.runsBot
        }
        do { try await messenger.send(BotReply(blocks: [Self.title("⬆️ Updating HerdOfMacs from \(previous) to \(new ?? "a new version")", settings.machineName)])) }
        catch { log("Cannot announce the new version", error: error) }
        let failure: CheckFailure
        do { return try await start(new, jobs: jobs, menu: menu, logFile: logFile) } catch let first as CheckFailure {
            if first.needsTelegram && mv_cancelled() == 0 {
                do { try await telegramWorks() } catch {
                    log("\(name) failed a check: \(first.text)", level: .ERR)
                    // A locked vault also explains the failed check. The installer's text would repeat it.
                    let secrets = (error as? SecretFailure)?.reason.replacingOccurrences(of: Credentials.unlockHint, with: "")
                    throw VitalsError("""
                        \(name) failed a check: \(secrets == nil ? first.text : "it cannot read the Telegram secrets").
                        The previous version cannot use Telegram now either, so \(new ?? "it") stays: \(secrets ?? "\(error)").
                        \(secrets == nil ? "When Telegram works again" : "To finish the update"), run this in a terminal on this Mac: \(secrets == nil ? "" : Credentials.unlockCommand + " && ")herd install
                        Then quit HerdOfMacs in the menu bar and open it again.
                        """)
                }
                // Telegram may have come back only now.
                do { return try await start(new, jobs: jobs, menu: menu, logFile: logFile) } catch let second as CheckFailure { failure = second }
            } else { failure = first }
        }
        // At shutdown every command fails, which says nothing about the new version.
        guard mv_cancelled() == 0 else { throw VitalsError("The check of \(name) failed: the update was interrupted. \(new ?? "It") stays installed.\nTo finish the update, run this in a terminal on this Mac: herd install") }
        let reason = "\(name) failed a check: \(failure.text)."
        log(reason, level: .ERR)
        let text: String
        do {
            try restoreApp()
            _ = try await start(old, jobs: jobs, menu: menu, logFile: logFile)
            text = """
                \(reason) Went back to \(previous), which runs now.
                The next release installs normally. To try \(new ?? "this one") again, run this in a terminal on this Mac: brew reinstall --cask herdofmacs && herd install
                """
        } catch {
            text = """
                \(reason) Going back to \(previous) failed: \((error as? CheckFailure)?.text ?? "\(error)"). \(paths.installedAppVersion ?? "No version") is installed.
                Run herd install on this Mac. If that does not help, the README explains how to restore the copy in \(savedApp.path).
                """
        }
        do { try FailedUpdate(version: new ?? "", text: text).write(paths) } catch { log("Cannot record the failed update", error: error) }
        throw VitalsError(text)
    }

    private func start(_ version: String?, jobs: [String], menu: DesktopApp?, logFile: URL?) async throws -> String {
        let printed = Result { try runner.output(paths.program.path, ["version"], timeout: 30) }
        guard let version, let text = try? printed.get(), text == "herd \(version)" else {
            throw CheckFailure(text: "herd version did not print \(version ?? "a version")")
        }
        let note: String
        // The installer reads the Telegram credentials, so a locked vault stops it too.
        do { note = try reinstall(paths.program, logFile: logFile) } catch { throw CheckFailure(text: "\(error)", needsTelegram: settings.telegramEnabled) }
        var restart: Error?
        // No version equals "", so this always restarts it.
        if let menu { do { _ = try await (menuApp() ?? menu).restartIfChanged(from: "") } catch { restart = error } }
        try await watch(version, jobs: jobs, menu: menu != nil)
        // An app that refuses to quit still runs the version from before, which is no fault of the new one.
        if let restart { throw VitalsError("\(note), but HerdOfMacs restart failed: \(restart). Quit HerdOfMacs in the menu bar and open it again.") }
        return note
    }
    /// Makes the menu bar app's copy the one to go back to.
    func useCopy(_ copy: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: savedApp.path) { try fm.removeItem(at: savedApp) }
        try fm.moveItem(at: copy, to: savedApp)
    }
    func menuApp() -> DesktopApp? { desktopApps().first { $0.identifier == "\(Paths.label).app" } }
    private func loaded(_ job: String) -> String? {
        try? runner.output("launchctl", ["print", "gui/\(getuid())/\(Paths.label).\(job)"], timeout: 10)
    }

    /// Returns once everything has worked without a break for `settle` seconds, with the same bot process.
    private func watch(_ version: String, jobs: [String], menu: Bool) async throws {
        let deadline = Date().addingTimeInterval(limit)
        var since = Date(), last: String?
        while true {
            var problem: CheckFailure?, bot: String?
            for job in jobs {
                guard let state = loaded(job) else { problem = CheckFailure(text: "the \(job) job is not loaded"); break }
                guard job == "bot" else { continue }
                bot = capture(#"^\s*pid = (\d+)"#, in: state)
                if bot == nil { problem = CheckFailure(text: "the bot is not running", needsTelegram: true) }
                else if readText(paths.data.appendingPathComponent("bot_ready")) != "\(bot!) herd \(version)\n" {
                    problem = CheckFailure(text: "the bot did not connect to Telegram", needsTelegram: true)
                }
            }
            // Last, so that a missing app counts even while Telegram is down.
            if menu && menuApp()?.exited() != false { problem = CheckFailure(text: "the menu bar app is not running") }
            if problem != nil || bot != last { since = Date(); last = bot }
            else if Date().timeIntervalSince(since) >= settle { return }
            guard Date() < deadline, mv_cancelled() == 0 else {
                throw problem ?? CheckFailure(text: "the bot keeps restarting", needsTelegram: true)
            }
            try await Task.sleep(nanoseconds: UInt64(interval * 1e9))
        }
    }
}

/// The last version that failed its checks, for the menu bar window. Homebrew still records that version
/// as installed, which is what keeps the next update from installing it again.
struct FailedUpdate {
    let version, text: String
    init(version: String, text: String) { self.version = version; self.text = text }
    init?(_ paths: Paths) {
        let parts = readText(Self.file(paths)).split(separator: "\n", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        self.init(version: parts[0], text: parts[1])
    }
    func write(_ paths: Paths) throws { try atomicWrite("\(version)\n\(text)", to: Self.file(paths)) }
    private static func file(_ paths: Paths) -> URL { paths.data.appendingPathComponent("failed_update") }
}
