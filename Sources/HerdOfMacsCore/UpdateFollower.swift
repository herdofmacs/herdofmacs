import CProcess
import Foundation

/// Runs in the menu bar app, which stays on the old version after a manual `brew upgrade`. It moves the
/// jobs to the installed version with the updater's checks, so the bot never has to restart itself.
/// It also renews the update job, which no update can replace while it runs.
/// Call `follow` once a minute, and never twice at the same time.
package final class UpdateFollower: @unchecked Sendable {
    package enum Result: Equatable, Sendable { case nothing, reopen, failed(String) }
    let paths: Paths, runner: Running, running: String
    let updater: () throws -> Updater
    private var seen: String?, tried: String?, renewed = false

    init(paths: Paths, runner: Running, running: String, updater: @escaping () throws -> Updater) {
        self.paths = paths; self.runner = runner; self.running = running; self.updater = updater
    }
    package convenience init() throws {
        let paths = try Paths(), runner = ProcessRunner()
        self.init(paths: paths, runner: runner, running: Application.version.replacingOccurrences(of: "herd ", with: "")) {
            let settings = try Settings.load(paths)
            return Updater(paths: paths, settings: settings, runner: runner,
                           messenger: (try? Telegram.notifier(paths, settings: settings)) ?? ConsoleMessenger(tag: "Telegram is unavailable"),
                           telegramWorks: { _ = try await Telegram(Credentials.load(paths, settings: settings)).request("getMe", fields: [:], timeout: 10) })
        }
    }
    /// Separate from `previous-app`, which must keep the version before the last update.
    private var copy: URL { paths.data.appendingPathComponent("running-app") }

    package func follow() async -> Result {
        guard paths.app != nil, let installed = paths.installedAppVersion else { return .nothing }
        let lockFile = paths.data.appendingPathComponent("update.lock")
        if installed == running {
            seen = nil
            let copied = Paths.appVersion(copy) == running
            // While an update runs, both wait for the next call.
            guard !copied || !renewed, let lock = try? JobLock(lockFile) else { return .nothing }
            defer { withExtendedLifetime(lock) {} }
            if !copied { do { try updater().saveApp(to: copy) } catch { log("Cannot keep a copy of HerdOfMacs \(running)", error: error) } }
            // Once in each start of the app: every update restarts it, and a failure would repeat.
            guard !renewed else { return .nothing }
            do {
                let updater = try updater()
                renewed = try Installer(paths: paths, settings: updater.settings, runner: runner).renewUpdateJob()
                return .nothing
            } catch {
                renewed = true
                let text = "The weekly update job was not renewed: \(error)\nTo renew it, run this in a terminal on this Mac: herd install"
                log("The weekly update job was not renewed. Run: herd install", error: error)
                return .failed(text)
            }
        }
        // Homebrew may still be copying, so the new version must be there for two calls.
        guard seen == installed else { seen = installed; return .nothing }
        // An updater that runs now checks the version itself.
        guard let lock = try? JobLock(lockFile) else { return .nothing }
        defer { withExtendedLifetime(lock) {} }
        // Once for each version: a second try would fail the same way and send the same message.
        // After that, only this app is old when someone ran `herd install` or Telegram came back.
        guard tried != installed else { return paths.botVersion(runner) == installed ? .reopen : .nothing }
        tried = installed
        do {
            let updater = try updater()
            guard Paths.appVersion(copy) == running else {
                throw VitalsError("HerdOfMacs \(installed) is installed, but the background jobs still run \(running). There is no copy of \(running) to go back to, so run this in a terminal on this Mac: herd install")
            }
            try updater.useCopy(copy)
            do { _ = try await updater.switchApp(from: running, menu: nil, logFile: nil) } catch {
                do {
                    try await updater.messenger.send(BotReply(blocks: [Updater.title("🟠 Update finished with errors", updater.settings.machineName),
                                                                      .heading("Errors"), .paragraph("• \(error)")]))
                } catch { log("Cannot report the failed update", error: error) }
                throw error
            }
            return .reopen
        } catch { log("Cannot move to HerdOfMacs \(installed)", error: error); return .failed("\(error)") }
    }
}
