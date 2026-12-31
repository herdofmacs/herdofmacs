import XCTest
@testable import HerdOfMacsCore

/// A fake Mac: Homebrew installs 1.1.0 over 1.0.0, and each flag breaks one thing in the new version.
final class UpdateWatchTests: TemporaryTest {
    private var app: URL { directory.appendingPathComponent("Applications/HerdOfMacs.app") }
    private let runner = RecordingRunner(), messenger = RecordingMessenger()
    private var badVersion = "1.1.0"
    private var herdStarts = true, installs = true, botStays = true, botConnects = true, menuStays = true, jobsLoad = true
    private var telegram = true, oldBroken = false
    private var pid = 100, menuRunning = false, menuVersion = "1.0.0"

    override func setUpWithError() throws {
        try super.setUpWithError()
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        paths = try Paths(environment: ["HOME": directory.path], repository: resources)
        try setVersion("1.0.0")
        runner.respond = { [unowned self] in try respond($0) }
    }
    private func setVersion(_ version: String) throws {
        let info = ["CFBundleShortVersionString": version, "CFBundleVersion": version, "CFBundleIdentifier": "com.herdofmacs.app"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: app.appendingPathComponent("Contents/Info.plist"))
    }
    private func respond(_ call: Invocation) throws -> ProcessResult {
        let version = paths.installedAppVersion ?? "", bad = version == badVersion || oldBroken
        func result(_ works: Bool, _ output: String = "") -> ProcessResult { ProcessResult(status: works ? 0 : 1, output: output) }
        switch (call.executable, call.arguments.first) {
        case ("topgrade", _):
            try setVersion("1.1.0")
            return result(true, "―― 12:00:00 - Summary ――\nHomebrew: OK\n")
        case ("brew", "upgrade"): try setVersion("1.1.0"); return result(true)
        case (paths.program.path, "version"): return result(!bad || herdStarts, "herd \(version)\n")
        case (paths.program.path, "install"):
            guard !bad || installs else { return result(false, "Checking\nherd: sudo needs a password\n") }
            pid += 1
            if !bad || botConnects { try atomicWrite("\(pid) herd \(version)\n", to: paths.data.appendingPathComponent("bot_ready")) }
            return result(true)
        case ("launchctl", "print"):
            guard call.arguments[1].hasSuffix(".bot") else { return result(!bad || jobsLoad || !call.arguments[1].hasSuffix(".compact")) }
            // launchd starts a crashing bot again and again, each time with a new process ID.
            if bad && !botStays { pid += 1; try atomicWrite("\(pid) herd \(version)\n", to: paths.data.appendingPathComponent("bot_ready")) }
            return result(true, "gui/501/com.herdofmacs.bot = {\n\tstate = running\n\texit timeout = 5\n\tpid = \(pid)\n}")
        default: return result(true)
        }
    }
    private func updater(_ settings: String = "{}") throws -> Updater {
        var updater = Updater(paths: paths, settings: try Settings.parse(settings), runner: runner, messenger: messenger)
        updater.desktopApps = { [unowned self] in
            guard menuRunning else { return [] }
            return [DesktopApp(name: "HerdOfMacs", identifier: "com.herdofmacs.app", url: app, exited: { !self.menuRunning },
                               quit: { self.menuRunning = false; return true }, reopen: {
                self.menuVersion = self.paths.installedAppVersion ?? ""
                self.menuRunning = self.menuVersion != self.badVersion || self.menuStays
            })]
        }
        updater.telegramWorks = { [unowned self] in if !telegram { throw VitalsError("offline") } }
        (updater.settle, updater.limit, updater.interval) = (0.03, 0.15, 0.01)
        return updater
    }
    /// Runs the weekly update and returns its report.
    private func update(_ settings: String = "{}") async throws -> String {
        _ = try await updater(settings).run()
        return try XCTUnwrap(messenger.messages.last)
    }
    private func status() throws -> String? { try Database(paths.database).query("SELECT status FROM update_runs ORDER BY id DESC LIMIT 1").first?["status"]?.string }

    func testAWorkingUpdateStays() async throws {
        menuRunning = true
        let report = try await update()
        XCTAssertEqual(paths.installedAppVersion, "1.1.0")
        XCTAssertEqual(menuVersion, "1.1.0")
        XCTAssertTrue(report.contains("herdofmacs: now 1.1.0, reinstalled"), report)
        XCTAssertTrue(report.contains("Restarted\n\nHerdOfMacs"), report)
        XCTAssertTrue(messenger.messages.dropFirst().first?.hasPrefix("⬆️ Updating HerdOfMacs from 1.0.0 to 1.1.0 · ") == true, "\(messenger.messages)")
        XCTAssertEqual(try status(), "OK")
    }
    func testEachFailureGoesBackAndSaysWhy() async throws {
        let failures: [(String, () -> Void)] = [
            ("herd version", { self.herdStarts = false }), ("installation failed: sudo needs a password", { self.installs = false }),
            ("restarting", { self.botStays = false }), ("did not connect", { self.botConnects = false }),
            ("menu bar app", { self.menuStays = false }), ("compact job", { self.jobsLoad = false })]
        for (reason, fail) in failures {
            (herdStarts, installs, botStays, botConnects, menuStays, jobsLoad) = (true, true, true, true, true, true)
            menuRunning = true
            try setVersion("1.0.0")
            fail()
            let report = try await update()
            XCTAssertEqual(paths.installedAppVersion, "1.0.0", reason)
            XCTAssertEqual(menuVersion, "1.0.0", reason)
            XCTAssertTrue(menuRunning, reason)
            XCTAssertEqual(readText(paths.data.appendingPathComponent("bot_ready")), "\(pid) herd 1.0.0\n", reason)
            for text in [reason, "HerdOfMacs 1.1.0 failed", "Went back to 1.0.0", "brew reinstall --cask herdofmacs && herd install"] { XCTAssertTrue(report.contains(text), report) }
            XCTAssertEqual(try status(), "FAILED")
        }
        // Otherwise macOS holds the restored app until someone approves it on the screen.
        XCTAssertEqual(runner.calls.filter { $0.executable == "/usr/bin/xattr" && $0.arguments.contains("com.apple.quarantine") }.count, failures.count)
    }
    func testNoRevertWhenTheOldVersionCannotReachTelegramEither() async throws {
        // The network is down or the vault is locked: the bot, or the installer's credential check, fails in both versions.
        telegram = false
        for fail in [{ self.botConnects = false }, { self.installs = false }] {
            (botConnects, installs) = (true, true)
            try setVersion("1.0.0")
            fail()
            let report = try await update()
            XCTAssertEqual(paths.installedAppVersion, "1.1.0")
            XCTAssertTrue(report.contains("1.1.0 stays"), report)
            XCTAssertTrue(report.contains("When Telegram works again, run this in a terminal on this Mac: herd install\n"), report)
        }
    }
    func testALockedVaultAfterTheUpdateSaysHowToFinish() async throws {
        installs = false
        var updater = try updater()
        updater.telegramWorks = { throw SecretFailure(reason: "GPG key is locked or missing" + Credentials.unlockHint, description: "long") }
        do { _ = try await updater.updateApp(); XCTFail("The failed setup was accepted") } catch {
            XCTAssertEqual("\(error)", """
                HerdOfMacs 1.1.0 failed a check: it cannot read the Telegram secrets.
                The previous version cannot use Telegram now either, so 1.1.0 stays: GPG key is locked or missing.
                To finish the update, run this in a terminal on this Mac: herd unlock credentials && herd install
                Then quit HerdOfMacs in the menu bar and open it again.
                """)
        }
    }
    func testAHomebrewFailureSaysHowToRetry() async throws {
        for step in ["update", "upgrade"] {
            runner.respond = { [unowned self] call in
                call.executable == "brew" && call.arguments.first == step ? ProcessResult(status: 1, output: "Error: no network") : try respond(call)
            }
            do { _ = try await updater().updateApp(); XCTFail("brew \(step) failed") } catch {
                for text in ["was not updated", "no network", "herd run update --app", "herd check permissions"] { XCTAssertTrue("\(error)".contains(text), "\(error)") }
            }
            XCTAssertEqual(paths.installedAppVersion, "1.0.0")
        }
    }
    func testTheWindowShowsWhyTheUpdateFailedAndNotOnlyTheLog() {
        func text(_ status: Int32, _ log: String) -> String { Monitor.updateResult(status: status, log: log, path: "/tmp/x.log") }
        let other = JobLog(job: "healthcheck").line("Health check", level: .INFO, fields: [:])!
        func line(_ message: String, error: String? = nil) -> String {
            JobLog(job: Monitor.updateJob).line(message, level: .INFO, fields: error.map { ["error": $0] } ?? [:])! + "\n" + other + "\n"
        }
        XCTAssertEqual(text(0, line("Checking") + line("herdofmacs: now 1.1.0")), "herdofmacs: now 1.1.0")
        XCTAssertEqual(text(Monitor.updateRefused, line("Unlock first")), "Unlock first")
        XCTAssertEqual(text(1, line("Checking") + line("The job failed", error: "No network.\nRetry")), "The update failed. No network.\nRetry\nLog: /tmp/x.log")
        XCTAssertEqual(text(9, other), "The update failed. To see why, run this in a terminal on this Mac: herd run update --app\nLog: /tmp/x.log")
    }
    func testAShortTelegramOutageGetsASecondCheck() async throws {
        botConnects = false
        var updater = try updater()
        updater.telegramWorks = { self.botConnects = true }
        _ = try await updater.run()
        XCTAssertEqual(paths.installedAppVersion, "1.1.0")
        XCTAssertEqual(try status(), "OK")
    }
    func testWithoutABotOnlyItsCheckIsSkipped() async throws {
        botConnects = false
        for settings in ["telegram: {enabled: false}", "telegram: {role: notifier}"] {
            jobsLoad = true
            try setVersion("1.0.0")
            _ = try await update(settings)
            XCTAssertEqual(paths.installedAppVersion, "1.1.0", settings)
            try setVersion("1.0.0")
            jobsLoad = false
            _ = try await update(settings)
            XCTAssertEqual(paths.installedAppVersion, "1.0.0", settings)
        }
    }
    func testAFailedRevertIsReported() async throws {
        (herdStarts, oldBroken) = (false, true)
        let report = try await update()
        XCTAssertTrue(report.contains("Going back to 1.0.0 failed"), report)
        XCTAssertTrue(report.contains("1.0.0 is installed"), report)
        XCTAssertTrue(report.contains("herd install"), report)
    }
    func testUpdateAndRestartSendsTheFailureAndThePanelShowsIt() async throws {
        botStays = false
        do { _ = try await updater().updateApp(); XCTFail("The bad version was accepted") }
        catch { XCTAssertTrue("\(error)".contains("Went back to 1.0.0"), "\(error)") }
        XCTAssertEqual(messenger.messages.count, 2)
        XCTAssertTrue(messenger.messages[0].contains("Updating HerdOfMacs from 1.0.0 to 1.1.0"))
        XCTAssertTrue(messenger.messages[1].contains("Went back to 1.0.0"))
        let monitor = Monitor(paths: paths, runner: runner)
        let same = monitor.dashboard(latestRelease: "1.1.0"), newer = monitor.dashboard(latestRelease: "1.2.0")
        XCTAssertNil(same.newVersion)
        XCTAssertTrue(try XCTUnwrap(same.updateFailure).contains("1.1.0 failed"))
        XCTAssertEqual(newer.newVersion, "1.2.0")
        XCTAssertNil(newer.updateFailure)
        try setVersion("1.1.0")
        XCTAssertNil(monitor.dashboard(latestRelease: "1.1.0").updateFailure)
    }
    /// The bot says which version it runs after a restart. A Mac without one must not stop at "Updating".
    func testUpdateAndRestartSaysThatANotifierRunsTheNewVersion() async throws {
        for (settings, expected) in [("telegram: {role: notifier}", ["⬆️ Updating HerdOfMacs from 1.0.0 to 1.1.0", "🟢 HerdOfMacs 1.1.0 is running"]), ("{}", ["⬆️ Updating HerdOfMacs from 1.0.0 to 1.1.0"])] {
            messenger.messages = []
            try setVersion("1.0.0")
            _ = try await updater(settings).updateApp()
            XCTAssertEqual(messenger.messages.map { $0.components(separatedBy: " · ")[0] }, expected)
        }
        // An announcement that does not arrive must not stop the update.
        messenger.fail = true
        try setVersion("1.0.0")
        _ = try await updater("telegram: {role: notifier}").updateApp()
        XCTAssertEqual(paths.installedAppVersion, "1.1.0")
    }
    /// The new version's installer needs the secrets, so Homebrew must not replace the app before they are readable.
    func testUpdateAndRestartChangesNothingWhileTheVaultIsLocked() async throws {
        var locked = try updater()
        locked.telegramProblem = { "GPG key is locked or missing · unlock: herd unlock credentials" }
        do { _ = try await locked.updateApp(); XCTFail("It updated with a locked vault") }
        catch { XCTAssertTrue(error is Updater.Refusal && "\(error)".hasSuffix("""
            GPG key is locked or missing.
            Run this in a terminal on this Mac: herd unlock credentials
            Then click "Update and restart" again.
            """), "\(error)") }
        XCTAssertEqual(runner.calls.map(\.executable), [])
        XCTAssertEqual(paths.installedAppVersion, "1.0.0")
        XCTAssertEqual(messenger.messages, [])
    }
    func testTheWindowKnowsThatALockedVaultBlocksTheUpdate() throws {
        let database = try Database(paths.database), monitor = Monitor(paths: paths, runner: runner)
        for (status, issue, blocked) in [("DEGRADED", "🟠 Telegram secrets · unavailable · dotsecenv: vault or secret unavailable", true), ("DEGRADED", "🟠 Swap · 18.00 GiB · normal: below 16", false),
                                         // One failed reading is common right after a wake.
                                         ("HEALTHY", "🟡 Telegram secrets · unavailable · dotsecenv: operation timed out", false)] {
            try database.insertHealth(["timestamp": .text(stamp()), "overall_status": .text(status), "issues": .text(issue)])
            XCTAssertEqual(monitor.dashboard(latestRelease: "1.1.0").updateBlock?.contains("1.1.0"), blocked ? true : nil, issue)
            XCTAssertNil(monitor.dashboard(latestRelease: "1.0.0").updateBlock, issue)
        }
    }
    private func follower() -> UpdateFollower {
        UpdateFollower(paths: paths, runner: runner, running: "1.0.0") { try self.updater() }
    }
    private func bot(_ version: String) throws { try atomicWrite("\(pid) herd \(version)\n", to: paths.data.appendingPathComponent("bot_ready")) }
    func testTheAppMovesTheJobsToAVersionInstalledByHand() async throws {
        let follower = follower()
        try bot("1.0.0")
        var result = await follower.follow()
        XCTAssertEqual(result, .nothing)
        XCTAssertEqual(Paths.appVersion(paths.data.appendingPathComponent("running-app")), "1.0.0")
        try setVersion("1.1.0")
        result = await follower.follow() // Homebrew may still be copying
        XCTAssertEqual(result, .nothing)
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "install" })
        result = await follower.follow()
        XCTAssertEqual(result, .reopen)
        XCTAssertEqual(paths.botVersion(runner), "1.1.0")
        XCTAssertEqual(Paths.appVersion(paths.data.appendingPathComponent("previous-app")), "1.0.0")
    }
    func testTheAppGoesBackWhenAVersionInstalledByHandFails() async throws {
        let follower = follower()
        try bot("1.0.0")
        _ = await follower.follow()
        botStays = false
        try setVersion("1.1.0")
        _ = await follower.follow()
        guard case .failed(let text) = await follower.follow() else { return XCTFail("accepted") }
        XCTAssertTrue(text.contains("Went back to 1.0.0"), text)
        XCTAssertEqual(paths.installedAppVersion, "1.0.0")
        XCTAssertEqual(paths.botVersion(runner), "1.0.0")
        XCTAssertTrue(messenger.messages.last!.contains("Went back to 1.0.0"))
        let result = await follower.follow()
        XCTAssertEqual(result, .nothing)
    }
    func testTheAppChangesNothingWithoutACopyToGoBackTo() async throws {
        let follower = follower()
        try bot("1.0.0")
        try setVersion("1.1.0")
        _ = await follower.follow()
        guard case .failed(let text) = await follower.follow() else { return XCTFail("accepted") }
        XCTAssertTrue(text.hasSuffix("herd install"), text)
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "install" })
        var result = await follower.follow()
        XCTAssertEqual(result, .nothing) // says it once
        try bot("1.1.0") // someone ran herd install
        result = await follower.follow()
        XCTAssertEqual(result, .reopen)
    }
    func testTheAppLeavesARunningUpdateAlone() async throws {
        let follower = follower()
        try bot("1.0.0")
        _ = await follower.follow()
        try setVersion("1.1.0")
        let lock = try JobLock(paths.data.appendingPathComponent("update.lock"))
        for _ in 0..<3 { let result = await follower.follow(); XCTAssertEqual(result, .nothing) }
        withExtendedLifetime(lock) {}
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "install" })
    }
    private var updateJob: URL { directory.appendingPathComponent("Library/LaunchAgents/com.herdofmacs.update.plist") }
    /// An update job from 0.10.0, which starts `herd update`.
    private func oldUpdateJob(program: String? = nil) throws {
        let template = repository.appendingPathComponent("launchd/com.herdofmacs.update.plist")
        let resources = app.appendingPathComponent("Contents/Resources/launchd")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: template, to: resources.appendingPathComponent(template.lastPathComponent))
        try FileManager.default.createDirectory(at: updateJob.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["ProgramArguments": [program ?? paths.program.path, "update"]], format: .xml, options: 0).write(to: updateJob)
    }
    private func updateCommand() throws -> [String]? {
        try (PropertyListSerialization.propertyList(from: Data(contentsOf: updateJob), format: nil) as? [String: Any])?["ProgramArguments"] as? [String]
    }
    private var updateJobCalls: [String] { runner.calls.filter { $0.arguments.last?.contains("com.herdofmacs.update") == true }.compactMap(\.arguments.first) }

    func testTheAppRenewsTheUpdateJobOnceNoUpdateRuns() async throws {
        try oldUpdateJob()
        let follower = follower(), respond = runner.respond
        var lock: JobLock? = try JobLock(paths.data.appendingPathComponent("update.lock"))
        for _ in 0..<2 { let result = await follower.follow(); XCTAssertEqual(result, .nothing) }
        XCTAssertEqual(try updateCommand(), [paths.program.path, "update"])
        withExtendedLifetime(lock) {}
        lock = nil
        // The weekly job starts before it takes the lock, and ends after it releases it.
        runner.respond = { $0.arguments.first == "print" ? ProcessResult(status: 0, output: "\tstate = running\n\tpid = 7\n") : try respond($0) }
        _ = await follower.follow()
        XCTAssertEqual(try updateCommand(), [paths.program.path, "update"])
        XCTAssertFalse(updateJobCalls.contains("bootout"))
        runner.respond = respond
        var result = await follower.follow()
        XCTAssertEqual(result, .nothing)
        XCTAssertEqual(try updateCommand(), [paths.program.path, "run", "update"])
        XCTAssertEqual(updateJobCalls.suffix(3), ["print", "bootout", "bootstrap"])
        let calls = runner.calls.count
        result = await follower.follow()
        XCTAssertEqual(result, .nothing)
        XCTAssertEqual(runner.calls.count, calls, "Renewed once")
    }
    func testTheAppLeavesAnotherInstallationsUpdateJobAlone() async throws {
        try oldUpdateJob(program: "/Users/me/.local/bin/herd")
        let result = await follower().follow()
        XCTAssertEqual(result, .nothing)
        XCTAssertEqual(try updateCommand(), ["/Users/me/.local/bin/herd", "update"])
        XCTAssertEqual(updateJobCalls, [])
    }
    func testTheAppDoesNotLoadAnUpdateJobThatIsOff() async throws {
        try oldUpdateJob()
        let follower = follower(), respond = runner.respond
        runner.respond = { $0.arguments.first == "print" ? ProcessResult(status: 113, output: "") : try respond($0) }
        _ = await follower.follow()
        XCTAssertEqual(try updateCommand(), [paths.program.path, "run", "update"])
        XCTAssertEqual(updateJobCalls, ["print"])
    }
    func testTheWindowSaysWhenTheUpdateJobCannotBeRenewed() async throws {
        try oldUpdateJob()
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Resources/launchd"))
        let follower = follower()
        guard case .failed(let text) = await follower.follow() else { return XCTFail("no message") }
        XCTAssertTrue(text.hasPrefix("The weekly update job was not renewed: ") && text.hasSuffix("herd install"), text)
        let result = await follower.follow()
        XCTAssertEqual(result, .nothing) // says it once
    }
    func testAnOldBotIsNamedInTheTerminalAndTheWindow() throws {
        try bot("1.0.0")
        try setVersion("1.1.0")
        XCTAssertEqual(Application.botNote(paths, runner, installed: "herd 1.1.0"), "The bot still runs 1.0.0. To restart it on this version, run: herd install")
        XCTAssertEqual(Application.botNote(paths, runner, installed: "herd 1.0.0"), "The bot runs this version too.")
        XCTAssertTrue(Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil).rows.contains { $0.value == "Running 1.0.0" })
        pid += 1 // the file is from a bot that ended
        XCTAssertNil(Application.botNote(paths, runner))
    }
    func testBotRecordsItsFirstPoll() async throws {
        let file = paths.data.appendingPathComponent("bot_ready")
        let loop = try BotLoop(transport: FakeBot(), offsetFile: paths.data.appendingPathComponent("bot_offset")) { _, _ in BotReply(text: "") }
        XCTAssertEqual(readText(file), "")
        try await loop.poll()
        XCTAssertEqual(readText(file), "\(ProcessInfo.processInfo.processIdentifier) \(Application.version)\n")
    }
    func testAnotherReaderOfTheBotDoesNotFailTheUpdate() async throws {
        let file = paths.data.appendingPathComponent("bot_ready"), bot = FakeBot()
        var time = Date(timeIntervalSince1970: 10_000)
        let loop = try BotLoop(transport: bot, offsetFile: paths.data.appendingPathComponent("bot_offset"), now: { time }) { _, _ in BotReply(text: "") }
        func poll(_ status: Int?) async { bot.pollStatus = status; try? await loop.poll() }
        await poll(401)
        XCTAssertEqual(readText(file), "")
        await poll(409)
        XCTAssertEqual(readText(file), "\(ProcessInfo.processInfo.processIdentifier) \(Application.version)\n")
        // A poll that works starts the minute again.
        time += 59; await poll(nil)
        time += 59; await poll(409)
        XCTAssertEqual(bot.messages, [])
        bot.fail = true
        time += 60; await poll(409)
        bot.fail = false
        for _ in 0..<2 { await poll(409) }
        XCTAssertEqual(bot.messages.count, 1)
        XCTAssertTrue(bot.messages[0].contains("reads the same bot"))
    }
}
