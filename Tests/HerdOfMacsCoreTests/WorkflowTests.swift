import XCTest
import CProcess
@testable import HerdOfMacsCore
#if os(macOS)
import Network
#endif

final class UpdateTests: TemporaryTest {
    let success = "tool 1 -> 2\n―― 12:00:00 - Summary ――\nHomebrew: OK\nRust: OK\n"
    func writeVersion(_ version: String, identifier: String = "test.app") throws {
        let info = ["CFBundleIdentifier": identifier, "CFBundleVersion": version]
        let data = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        let contents = directory.appendingPathComponent("Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try data.write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
    }

    func testUpdatedDesktopReopensOnlyAfterExit() async throws {
        try writeVersion("1")
        var events: [String] = []
        var polls = 0
        let app = DesktopApp(name: "Claude", identifier: "test.app", url: directory, exited: {
            polls += 1
            return polls >= 3
        }, quit: { events.append("quit"); return true }, reopen: {
            XCTAssertGreaterThanOrEqual(polls, 3)
            events.append("reopen")
        })
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        runner.respond = { [success] call in
            XCTAssertEqual(call.executable, "topgrade")
            try self.writeVersion("2")
            return ProcessResult(status: 0, output: success)
        }
        let updater = Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner,
                              messenger: messenger, desktopApps: { [app] })
        let status = try await updater.run()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(events, ["quit", "reopen"])
        XCTAssertTrue(messenger.messages.last?.hasSuffix("Restarted\n\nClaude") == true)
        events = []
        _ = try await updater.run()
        XCTAssertTrue(events.isEmpty, "Unchanged version")
    }

    func testDryRunAndFailedUpdateLeaveDesktopAlone() async throws {
        try writeVersion("1")
        let app = DesktopApp(name: "Codex", identifier: "test.app", url: directory, exited: { false },
                             quit: { XCTFail("Unexpected quit"); return false }, reopen: { XCTFail("Unexpected launch") })
        let runner = RecordingRunner()
        runner.respond = { [success] call in
            let dry = call.arguments.contains("--dry-run")
            try self.writeVersion(dry ? "2" : "3")
            return ProcessResult(status: dry ? 0 : 1, output: success)
        }
        let updater = Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner,
                              messenger: RecordingMessenger(), desktopApps: { [app] })
        _ = try await updater.run(dryRun: true)
        _ = try await updater.run()
    }

    func testDesktopRefusalTimeoutAndIdentityMismatchNeverLaunch() async throws {
        try writeVersion("2")
        var quits = 0
        let app = DesktopApp(name: "Claude", identifier: "test.app", url: directory, exited: { false },
                             quit: { quits += 1; return quits == 2 }, reopen: { XCTFail("Unexpected launch") })
        for expected in ["quit declined", "still running after quit request", "version check failed"] {
            if quits == 2 { try writeVersion("3", identifier: "other.app") }
            do { _ = try await app.restartIfChanged(from: "/1", attempts: 0); XCTFail() }
            catch { XCTAssertEqual(String(describing: error), expected) }
        }
        XCTAssertEqual(quits, 2)
    }

    func testDesktopAlreadyQuitByInstallerReportsReopenFailure() async throws {
        try writeVersion("1")
        let app = DesktopApp(name: "Codex", identifier: "test.app", url: directory, exited: { true },
                             quit: { XCTFail("App has exited"); return false }, reopen: { throw VitalsError("offline") })
        let runner = RecordingRunner()
        runner.respond = { [success] _ in
            try self.writeVersion("2")
            return ProcessResult(status: 0, output: success)
        }
        let updater = Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner,
                              messenger: RecordingMessenger(), desktopApps: { [app] })
        let status = try await updater.run()
        XCTAssertNotEqual(status, 0)
        let row = try Database(paths.database).query("SELECT status,restarted FROM update_runs").first
        XCTAssertEqual(row?["status"], .text("FAILED"))
        XCTAssertEqual(row?["restarted"], .text("Codex (restart failed: could not reopen)"))
    }
    func testSummaryAndFailureStatuses() {
        let summary = UpdateSummary("\u{1b}[31mtool 1 -> 2\u{1b}[0m\n―― 12:00:00 - Summary ――\nHomebrew: OK\nRust: FAILED\n")
        XCTAssertEqual(summary.ok, 1)
        XCTAssertEqual(summary.failed, ["Rust"])
        XCTAssertEqual(summary.updated, ["tool 1 -> 2"])
        XCTAssertEqual(summary.status(ProcessResult(status: 0, output: "")), "FAILED")
        XCTAssertEqual(summary.status(ProcessResult(status: 124, output: "", timedOut: true)), "TIMEOUT")
        XCTAssertEqual(UpdateSummary("crash").status(ProcessResult(status: 1, output: "")), "ERROR")
    }
    // Lines from real topgrade 18 logs.
    private let realRun = """
        ―― 23:56:07 - mise ――
        mise ✗ pnpm@12.25.1  798ms · failed: GitHub artifact attestations verification failed
        Upgraded 1 tool:
          node 26.13.1 → 26.14.0
        DEBUG error: not for the report
        mise ERROR Failed to install aqua:pnpm/pnpm@12: verification failed
           0: Command failed: `/opt/homebrew/bin/mise upgrade --yes`
        ―― 04:00:20 - rustup ――
          stable-aarch64-apple-darwin updated - rustc 1.101.0 (4fe83d837 2026-12-22) (from rustc 1.100.1 (20ddd0171 2026-11-25))
        ―― 04:00:27 - Node Package Manager ――
        npm notice New major version of npm available! 11.21.3 -> 12.2.3
        ―― 04:00:29 - Claude Code ――
        Successfully updated from 2.1.356 to version 2.1.358
        ―― 04:00:36 - Claude Code Plugins ――
        ✔ Plugin "tasks" updated from 0.4.0 to 0.7.1 for scope user. Restart to apply changes.
        ―― 04:00:50 - Brew ――
        ==> Upgrading libksba
          1.9.2 -> 1.9.3\u{20}
        ==> Upgraded 2 outdated packages
        libksba     1.9.2      -> 1.9.3
        fontconfig  2.18.4     -> 2.19.0
        ―― 23:11:41 - Brew - Cask ――
        ==> Upgrading dotsecenv
          0.15.1 -> 0.15.2
        dotsecenv/tap/dotsecenv  0.15.1 -> 0.15.2
        ―― 23:11:50 - worktrees ――
           62cfbe2..04bbf74  main       -> origin/main
        ―― 23:12:00 - Summary ――
        mise: FAILED
        rustup: OK
        npm: OK
        Claude Code: OK
        Claude Code Plugins: OK
        Brew (ARM): OK
        Brew Cask (ARM): OK
        """
    func testSummaryReadsUpdatesAndErrorsFromEachTool() {
        let summary = UpdateSummary(realRun)
        XCTAssertEqual(summary.updated, ["node 26.13.1 -> 26.14.0", "Rust 1.100.1 -> 1.101.0", "Claude Code 2.1.356 -> 2.1.358", "tasks 0.4.0 -> 0.7.1",
                                          "libksba 1.9.2 -> 1.9.3", "fontconfig 2.18.4 -> 2.19.0", "dotsecenv 0.15.1 -> 0.15.2"])
        XCTAssertEqual(summary.errors, ["mise: Failed to install aqua:pnpm/pnpm@12: verification failed"])
        // Without one error block for each failed step, only the names are certain.
        XCTAssertEqual(UpdateSummary("―― 12:00:00 - Summary ――\nRust: FAILED\n").errors, ["Rust: failed. The attached log has the reason."])
        XCTAssertEqual(UpdateSummary("starting\n\nerror: unexpected argument\n").errors, ["starting\nerror: unexpected argument"])
    }
    func testReportSaysWhatHappened() throws {
        func report(_ output: String, _ status: String, restarted: [String] = [], notes: [String] = []) -> String {
            Updater.report(name: "Mini", status: status, dryRun: false, seconds: 84, summary: UpdateSummary(output), restarted: restarted, notes: notes).text
        }
        let quiet = report("―― 12:00:00 - Summary ――\nHomebrew: OK\nnpm: OK\n", "OK")
        XCTAssertEqual(quiet, "🟢 Update finished · Mini\n\nNo new versions reported. 2 steps succeeded in 1 min.")
        let mixed = report(realRun, "FAILED", restarted: ["Claude", "Codex (restart failed: could not reopen)"], notes: ["herdofmacs: now 1.1.0, reinstalled"])
        XCTAssertTrue(mixed.hasPrefix("🟠 Update finished with errors · Mini\n\n7 new versions installed. 6 steps succeeded and 1 failed in 1 min."), mixed)
        let errors = try XCTUnwrap(mixed.range(of: "Errors")), installed = try XCTUnwrap(mixed.range(of: "Installed\n"))
        XCTAssertLessThan(errors.lowerBound, installed.lowerBound)
        XCTAssertTrue(mixed.contains("• mise: Failed to install") && mixed.contains("• Codex (restart failed: could not reopen)"))
        XCTAssertTrue(mixed.contains("To retry, send /run_update or run herd run update on this Mac.") && mixed.contains("Quit and open the listed apps"), mixed)
        XCTAssertTrue(mixed.contains("libksba      1.9.2 → 1.9.3"), mixed)
        XCTAssertTrue(mixed.hasSuffix("Restarted\n\nClaude\n\nherdofmacs: now 1.1.0, reinstalled"), mixed)
        XCTAssertTrue(report("half", "TIMEOUT").hasPrefix("🔴 Update timed out · Mini"))
        XCTAssertTrue(report("half", "ERROR").contains("• half\n\nTo retry, "))
        // Its own text says how to finish. Another update would not.
        XCTAssertFalse(report("―― 12:00:00 - Summary ――\nHomebrew: OK\n", "FAILED", notes: ["HerdOfMacs 1.1.0 failed a check"]).contains("To retry"))
        let many = (1...40).map { "tool\($0)  1 -> 2" }.joined(separator: "\n")
        XCTAssertTrue(report(many + "\n―― 12:00:00 - Summary ――\nHomebrew: OK\n", "OK").contains("and 10 more"))
    }
    func testStartIsAnnouncedAndAFailedAnnouncementDoesNotStopTheUpdate() async throws {
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        runner.respond = { [success] _ in
            XCTAssertEqual(messenger.messages.count, 1)
            return ProcessResult(status: 0, output: success)
        }
        _ = try await Updater(paths: paths, settings: try Settings.parse("machine_name: Mini"), runner: runner, messenger: messenger).run()
        XCTAssertTrue(messenger.messages[0].hasPrefix("▶️ Update started · Mini"), messenger.messages[0])
        XCTAssertEqual(messenger.messages.count, 2)
        messenger.fail = true
        runner.respond = { [success] _ in messenger.fail = false; return ProcessResult(status: 0, output: success) }
        let status = try await Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner, messenger: messenger).run()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(messenger.messages.count, 3)
    }
    func testDryRunRecordsResultWithoutRestartOrSelfUpdate() async throws {
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        runner.respond = { [success] _ in ProcessResult(status: 0, output: success) }
        let config = "update:\n  self_update: true\n  tools: [brew_formula]\n  restart: [{label: com.test.job}]\n"
        let file = paths.config.appendingPathComponent("config.yaml")
        try atomicWrite(config, to: file)
        let settings = try Settings.load(paths)
        let updater = Updater(paths: paths, settings: settings, runner: runner, messenger: messenger)
        let status = try await updater.run(dryRun: true)
        XCTAssertEqual(status, 0)
        XCTAssertEqual(runner.calls.map(\.executable), ["topgrade"])
        XCTAssertTrue(runner.calls[0].arguments.contains("--dry-run"))
        XCTAssertTrue(runner.calls[0].arguments.contains("brew_formula"))
        XCTAssertEqual(try Database(paths.database).query("SELECT status FROM update_runs")[0]["status"], .text("OK"))
        XCTAssertEqual(try Database(paths.database).query("SELECT dry_run FROM update_runs")[0]["dry_run"]?.double, 1)
        XCTAssertTrue(messenger.messages.last?.contains("Dry run finished") == true)
        XCTAssertTrue(messenger.messages.last?.contains("herd check config --repair") == true)
        XCTAssertEqual(readText(file), config)
        let logs = try FileManager.default.contentsOfDirectory(at: paths.data.appendingPathComponent("update-logs"), includingPropertiesForKeys: nil)
        XCTAssertTrue(readText(try XCTUnwrap(logs.first)).contains("update.tools excludes marketplace steps"))
        XCTAssertFalse(Updater.running(paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.data.appendingPathComponent("update.pid").path))
    }
    func testSelfUpdateInstallsHerdFromTheCheckout() throws {
        let runner = RecordingRunner()
        var revision = "before"
        runner.respond = { invocation in
            let output: String
            switch invocation.arguments {
            case ["symbolic-ref", "--short", "HEAD"]: output = "main"
            case ["symbolic-ref", "--short", "refs/remotes/origin/HEAD"]: output = "origin/main"
            case ["rev-parse", "HEAD"]: output = revision
            case ["pull", "--ff-only", "--quiet"]: revision = "after"; output = ""
            default: output = ""
            }
            return ProcessResult(status: 0, output: output)
        }
        let updater = Updater(paths: paths, settings: try Settings.parse("{}"), runner: runner, messenger: RecordingMessenger())
        _ = try updater.updateCheckout(logFile: directory.appendingPathComponent("update.log"))
        XCTAssertEqual(runner.calls.last?.executable, repository.appendingPathComponent("bin/herd").path)
        XCTAssertEqual(runner.calls.last?.arguments, ["install", "--from-update"])
    }

    func testChangedVersionRestartsJobAndUnchangedVersionDoesNot() async throws {
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        var checks = 0
        runner.respond = { [success] invocation in
            if invocation.executable == "/bin/bash" { checks += 1; return ProcessResult(status: 0, output: checks == 1 ? "v1" : "v2") }
            return ProcessResult(status: 0, output: invocation.executable == "topgrade" ? success : "")
        }
        let settings = try Settings.parse("update: {restart: [{label: com.example.worker, check: 'tool --version'}]}")
        let status = try await Updater(paths: paths, settings: settings, runner: runner, messenger: messenger).run()
        XCTAssertEqual(status, 0)
        XCTAssertEqual(runner.calls.last?.executable, "launchctl")
        XCTAssertTrue(runner.calls.last?.arguments.last?.hasSuffix("/com.example.worker") == true)
        runner.calls = []; checks = 2
        _ = try await Updater(paths: paths, settings: settings, runner: runner, messenger: messenger).run()
        XCTAssertFalse(runner.calls.contains { $0.executable == "launchctl" })
    }
    func testTimeoutIsRecordedAndLogAttached() async throws {
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        runner.respond = { _ in ProcessResult(status: 124, output: "timed out", timedOut: true) }
        let status = try await Updater(paths: paths, settings: Settings.parse("{}"), runner: runner, messenger: messenger).run()
        XCTAssertEqual(status, 124)
        XCTAssertEqual(try Database(paths.database).query("SELECT status FROM update_runs")[0]["status"], .text("TIMEOUT"))
        XCTAssertEqual(messenger.documents.count, 1)
    }
    func testSpawnFailureDoesNotLeaveRunningRowOrPID() async throws {
        let runner = RecordingRunner(), messenger = RecordingMessenger()
        runner.respond = { _ in throw VitalsError("missing executable") }
        do { _ = try await Updater(paths: paths, settings: Settings.parse("{}"), runner: runner, messenger: messenger).run(); XCTFail() } catch {}
        XCTAssertEqual(try Database(paths.database).query("SELECT status FROM update_runs")[0]["status"], .text("ERROR"))
        XCTAssertFalse(Updater.running(paths))
    }
}

final class FakeBot: BotTransport {
    let chatID: String
    init(chatID: String = "42") { self.chatID = chatID }
    var messages: [String] = []
    var fail = false
    var pollStatus: Int?
    var replies: [BotReply] = []
    var answered: [String] = []
    func send(_ text: String) async throws { if fail { throw VitalsError("offline") }; messages.append(text) }
    func send(_ reply: BotReply) async throws { try await send(reply.text); replies.append(reply) }
    func answer(callback id: String) async throws { answered.append(id) }
    func document(_ file: URL, caption: String) async throws {}
    func poll(offset: Int64) async throws -> [BotUpdate] { if let pollStatus { throw Telegram.Rejection(status: pollStatus) }; return [] }
    func configure() async throws {}
    func typing() async throws {}
}
/// SIGHUPs handled so far. A signal handler cannot capture test state.
private var hangups: sig_atomic_t = 0

final class BotTests: TemporaryTest {
    func updates(_ text: String) throws -> [BotUpdate] { try JSONDecoder().decode([BotUpdate].self, from: Data(text.utf8)) }
    func testMessagesWaitForTheNextStartOnceTheBotIsStopping() async throws {
        var stopping = false, commands: [String] = []
        let file = directory.appendingPathComponent("offset")
        let loop = try BotLoop(transport: FakeBot(), offsetFile: file, stopping: { stopping }) { command, _ in
            commands.append(command.name); stopping = true
            return BotReply(text: "done")
        }
        try await loop.process(updates("""
        [{"update_id":10,"message":{"chat":{"id":42},"text":"/first"}},
         {"update_id":11,"message":{"chat":{"id":42},"text":"/second"}}]
        """))
        XCTAssertEqual(commands, ["first"])
        XCTAssertEqual(readText(file), "11\n")
    }
    func testReloadBetweenUpdatesSwitchesAuthorizationAndRepliesTogether() async throws {
        let previous = signal(SIGHUP) { mv_request_reload($0); hangups += 1 }
        defer { signal(SIGHUP, previous) }
        let old = FakeBot(), new = FakeBot(chatID: "7")
        var reloads = 0
        let file = directory.appendingPathComponent("offset")
        let loop = try BotLoop(transport: old, offsetFile: file, reload: {
            reloads += 1
            if reloads == 1 { throw VitalsError("locked") }
            return new
        }) { command, messenger in
            try await messenger.send("ack \(command.name)")
            if command.name == "first" || command.name == "second" {
                // Linux dispatch workers block SIGHUP. raise targets the calling thread.
                var hup = sigset_t(), saved = sigset_t()
                sigemptyset(&hup); sigaddset(&hup, SIGHUP)
                XCTAssertEqual(pthread_sigmask(SIG_UNBLOCK, &hup, &saved), 0)
                let before = hangups
                XCTAssertEqual(raise(SIGHUP), 0)
                // macOS can deliver the signal on another thread after raise returns.
                for _ in 0..<5000 where hangups == before { usleep(1000) }
                XCTAssertEqual(pthread_sigmask(SIG_SETMASK, &saved, nil), 0)
            }
            return BotReply(text: command.name)
        }
        try await loop.process(updates("""
        [{"update_id":10,"message":{"chat":{"id":42},"text":"/first"}},
         {"update_id":11,"message":{"chat":{"id":42},"text":"/second"}},
         {"update_id":12,"message":{"chat":{"id":42},"text":"/run_update"}},
         {"update_id":13,"callback_query":{"id":"old","data":"/run_update","message":{"chat":{"id":42}}}},
         {"update_id":14,"callback_query":{"id":"new","data":"/help","message":{"chat":{"id":7}}}}]
        """))
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(old.messages, ["ack first", "first", "ack second", "second"])
        XCTAssertEqual(old.answered, [])
        XCTAssertEqual(new.messages, ["ack help", "help"])
        XCTAssertEqual(new.answered, ["new"])
        XCTAssertEqual(readText(file), "15\n")
        XCTAssertEqual(mv_cancelled(), 0)
    }
    func testExactCommandNormalization() {
        let typed = ParsedCommand("new_session --agent claude Owner/Repo")
        for same in ["/NEW-SESSION@MyBot --agent claude Owner/Repo", "/new session —agent claude Owner/Repo", "/new s --agent claude Owner/Repo"] {
            XCTAssertEqual(ParsedCommand(same), typed, same)
        }
        XCTAssertEqual(ParsedCommand("/list d").name, "list_directories")
        XCTAssertNotEqual(ParsedCommand("/status_bad").name, "status")
        XCTAssertEqual(ParsedCommand("/history 20").arguments, ["20"])
    }
    func testUnauthorizedUpdatesAreAcknowledgedWithoutDispatch() async throws {
        let bot = FakeBot(); var commands: [String] = []
        let file = directory.appendingPathComponent("offset")
        let loop = try BotLoop(transport: bot, offsetFile: file) { command, _ in commands.append(command.name); return BotReply(text: "done") }
        try await loop.process(updates("""
        [{"update_id":10,"message":{"chat":{"id":7},"text":"/run_update"}},
         {"update_id":11,"message":{"chat":{"id":42},"text":"/history 2"}}]
        """))
        XCTAssertEqual(commands, ["history"])
        XCTAssertEqual(bot.messages, ["done"])
        let offset = await loop.offset
        XCTAssertEqual(offset, 12)
        XCTAssertEqual(readText(file), "12\n")
    }
    func testMessagesWithoutALeadingSlashGetNoAnswer() async throws {
        let bot = FakeBot(); var commands: [ParsedCommand] = []
        let loop = try BotLoop(transport: bot, offsetFile: directory.appendingPathComponent("offset")) { command, _ in commands.append(command); return BotReply(text: "ok") }
        try await loop.process(updates("""
        [{"update_id":30,"message":{"chat":{"id":42},"text":"update"}},
         {"update_id":31,"message":{"chat":{"id":42},"text":"please /run_update"}},
         {"update_id":32,"message":{"chat":{"id":42},"text":"/history 2"}}]
        """))
        XCTAssertEqual(commands, [ParsedCommand("/history 2")])
        XCTAssertEqual(bot.messages, ["ok"])
        let offset = await loop.offset
        XCTAssertEqual(offset, 33)
    }
    func testTappedButtonRunsItsCommandOnlyInTheAuthorizedChat() async throws {
        let bot = FakeBot(); var commands: [ParsedCommand] = []
        let loop = try BotLoop(transport: bot, offsetFile: directory.appendingPathComponent("offset")) { command, _ in commands.append(command); return BotReply(text: "ok") }
        try await loop.process(updates("""
        [{"update_id":20,"callback_query":{"id":"cb1","data":"/new_s --agent claude Owner/A","message":{"chat":{"id":7}}}},
         {"update_id":21,"callback_query":{"id":"cb2","data":"/new_s --agent claude Owner/A","message":{"chat":{"id":42}}}}]
        """))
        XCTAssertEqual(commands, [ParsedCommand("/new_session --agent claude Owner/A")])
        XCTAssertEqual(bot.answered, ["cb2"])
        XCTAssertEqual(bot.messages, ["ok"])
        let offset = await loop.offset
        XCTAssertEqual(offset, 22)
    }
    func testDeliveryFailureCannotReplaySideEffects() async throws {
        let bot = FakeBot(); bot.fail = true; var runs = 0
        let loop = try BotLoop(transport: bot, offsetFile: directory.appendingPathComponent("offset")) { _, _ in runs += 1; return BotReply(text: "started") }
        let batch = try updates("[{\"update_id\":1,\"message\":{\"chat\":{\"id\":42},\"text\":\"/run_update\"}}]")
        do { try await loop.process(batch); XCTFail() } catch {}
        bot.fail = false
        try await loop.process(batch)
        XCTAssertEqual(runs, 1)
        let offset = await loop.offset
        XCTAssertEqual(offset, 2)
    }
    func testMenuMatchesREADMEAndDispatchTable() throws {
        XCTAssertEqual(BotCommand.all.count, 18)
        XCTAssertEqual(Set(BotCommand.all.map(\.name)).count, 18)
        let readme = try String(contentsOf: repository.appendingPathComponent("README.md"))
        for command in BotCommand.all { XCTAssertTrue(readme.contains(command.menu), command.menu) }
    }
    func testUnicodeChunkingStaysWithinTelegramLimit() {
        let text = String(repeating: "😀 café ", count: 1400)
        let chunks = Telegram.chunks(text)
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertEqual(chunks.joined(), text)
        XCTAssertTrue(chunks.allSatisfy { $0.utf16.count <= 4000 })
    }
    func testHistoryValidatesCountBeforeQuery() async throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for input in ["history -1", "history 1;DROP", "history 2 extra"] {
            do { _ = try await dispatcher.reply(ParsedCommand(input), ack: { _ in }); XCTFail(input) } catch {}
        }
    }
    func testUpdateKicksExistingJob() async throws {
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: runner)
        let old = try await dispatcher.reply(ParsedCommand("/upgrade"), ack: { _ in })
        XCTAssertTrue(old.text.contains("Unknown command"))
        do { _ = try await dispatcher.reply(ParsedCommand("/run_update now"), ack: { _ in }); XCTFail() } catch {}
        XCTAssertTrue(runner.calls.isEmpty)
        let reply = try await dispatcher.reply(ParsedCommand("/RUN_UPDATE@MyBot"), ack: { _ in })
        XCTAssertTrue(reply.text.contains("/update_log"))
        XCTAssertEqual(runner.calls.map(\.executable), ["launchctl"])
        XCTAssertEqual(runner.calls.first?.arguments, ["kickstart", "gui/\(getuid())/\(Paths.label).update"])
    }
}

final class SessionAndInstallTests: TemporaryTest {
    let runningServer = #"{"status":"running","socketPath":"/tmp/test codex.sock"}"#
    func sessions(runner: Running = RecordingRunner()) throws -> Sessions {
        let settings = try Settings.parse("remote_control: {projects_dir: '\(directory.path)/projects', worktree: never}")
        return Sessions(paths: paths, settings: settings, runner: runner, environment: ["HERDOFMACS_RC_STARTUP_WAIT": "0"], codexRequest: { socket, method, _ in
            XCTAssertEqual(socket, "/tmp/test codex.sock")
            return method == "remoteControl/status/read" ? ["status": "connected"] : [:]
        })
    }
    /// Records that the agent trusts these folders, as Claude and Codex do.
    func trust(_ agent: String, _ folders: [URL]) throws {
        if agent == "claude" {
            let projects = Dictionary(uniqueKeysWithValues: folders.map { ($0.path, ["hasTrustDialogAccepted": true]) })
            try JSONSerialization.data(withJSONObject: ["projects": projects]).write(to: directory.appendingPathComponent(".claude.json"))
        } else {
            let toml = folders.map { "[projects.\"\($0.path)\"]\ntrust_level = \"trusted\"\n" }.joined(separator: "\n")
            try atomicWrite(toml, to: directory.appendingPathComponent(".codex/config.toml"))
        }
    }
    func project(_ relative: String) throws -> URL {
        let url = directory.appendingPathComponent("projects/" + relative)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url.resolvingSymlinksInPath()
    }
    func testTrustRecordsDecideTheFolderList() throws {
        let a = try project("Owner/A"), b = try project("Owner/B"), worktree = try project("Owner/A/.claude/worktrees/x")
        let other = try project("Other/C")
        try trust("claude", [a, worktree, other.deletingLastPathComponent(), directory.appendingPathComponent("projects/Gone/Repo")])
        try atomicWrite("""
        [projects."\(b.path)"]
        trust_level = "trusted"

        [projects.'\(other.path)']
        trust_level = "untrusted"
        """, to: directory.appendingPathComponent(".codex/config.toml"))
        let sessions = try sessions()
        XCTAssertEqual(sessions.trustedProjects("claude"), ["Owner/A"])
        XCTAssertEqual(sessions.trustedProjects("codex"), ["Owner/B"])
        let reply = try sessions.directories(), listing = reply.text
        XCTAssertTrue(listing.contains("Claude:\n  Owner/A"), listing)
        XCTAssertTrue(listing.contains("Codex:\n  Owner/B"), listing)
        XCTAssertFalse(listing.contains("Other/C"))
        XCTAssertTrue(reply.blocks[0].html.contains("<code>~/projects</code>:"), reply.blocks[0].html)
    }
    func testUntrustedFolderIsRefusedBeforeAnythingStarts() async throws {
        let a = try project("Owner/A"); _ = try project("Owner/B")
        try trust("claude", [a])
        let runner = RecordingRunner()
        do { _ = try await sessions(runner: runner).start(agent: "claude", project: "Owner/B", requestedName: nil, ack: { _ in }); XCTFail() }
        catch { XCTAssertTrue(String(describing: error).contains("isn't trusted for Claude"), "\(error)") }
        XCTAssertTrue(runner.calls.isEmpty)
    }
    func testSessionCommandWithoutFolderOffersTrustedFoldersAsButtons() async throws {
        try trust("claude", [try project("Owner/A"), try project("Owner/" + String(repeating: "x", count: 60))])
        let settings = try Settings.parse("remote_control: {projects_dir: '\(directory.path)/projects', worktree: never}")
        let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: RecordingRunner())
        let agents = try await dispatcher.reply(ParsedCommand("/new_session"), ack: { _ in })
        XCTAssertEqual(agents.buttons.map { $0[0].data }, ["/new_session --agent claude", "/new_session --agent codex"])
        let chosen = try await dispatcher.reply(ParsedCommand("/new_session Owner/A --name fix"), ack: { _ in })
        XCTAssertEqual(chosen.buttons[0][0].data, "/new_session --agent claude Owner/A --name fix")
        do { _ = try await dispatcher.reply(ParsedCommand("/new_session --agent other"), ack: { _ in }); XCTFail() }
        catch { XCTAssertTrue(String(describing: error).contains("--agent must be claude or codex. Use /new_session [--agent"), "\(error)") }
        let claude = try await dispatcher.reply(ParsedCommand(agents.buttons[0][0].data), ack: { _ in })
        XCTAssertEqual(claude.buttons, [[BotReply.Button(text: "Owner/A", data: "/new_s --agent claude Owner/A")]])
        XCTAssertTrue(claude.text.contains("type /new_session --agent claude Owner/xxx"))
        XCTAssertTrue(claude.text.contains("Too long for a button"))
        let codex = try await dispatcher.reply(ParsedCommand("/new_session --agent codex"), ack: { _ in })
        XCTAssertTrue(codex.buttons.isEmpty)
        XCTAssertTrue(codex.text.contains("No folders in ~/git are trusted for Codex"))
        // Telegram shows a bare `/git` as a command, and tapping it fails.
        let help = try await dispatcher.reply(ParsedCommand("/help"), ack: { _ in })
        for reply in [claude, codex, help] {
            let html = reply.blocks.map(\.html).joined()
            XCTAssertEqual(html.components(separatedBy: "<code>~/git</code>").count, 2, html)
            XCTAssertEqual(html.components(separatedBy: "~/git").count, 2, html)
        }
    }
    func testKillPickerPaginatesAndTargetsSelectedAgent() async throws {
        let runner = RecordingRunner()
        let names = (0..<19).map { "s" + String(format: "%02d", $0) }
        runner.respond = { invocation in
            ProcessResult(status: 0, output: invocation.arguments.first == "list-sessions"
                          ? (names.map { $0 + "-codex|1|/repo|0|codex|0" } + ["shared-claude|1|/a|b|0|claude|0", "claude-mine|1||0||"]).joined(separator: "\n") : "")
        }
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse(""), runner: runner)
        let list = try await dispatcher.reply(ParsedCommand("/list_sessions"), ack: { _ in })
        let rows = list.blocks[0].plain.components(separatedBy: "\n")
        XCTAssertEqual(rows.count, 21, "The user's own session is not listed")
        XCTAssertTrue(rows[0].hasPrefix("Session        Agent   Started"), rows[0])
        XCTAssertNotNil(rows[20].range(of: #"^shared-claude  claude  \d+ days ago  running  no        /a\|b$"#, options: .regularExpression), rows[20])
        let first = try await dispatcher.reply(ParsedCommand("/kill_session"), ack: { _ in })
        XCTAssertTrue(first.text.contains("Page 1 of 3"))
        XCTAssertEqual(first.buttons.count, 9)
        XCTAssertEqual(first.buttons.last?.first?.data, "/kill_session --page 2")
        let second = try await dispatcher.reply(ParsedCommand(first.buttons.last!.first!.data), ack: { _ in })
        XCTAssertEqual(second.buttons.last?.map(\.text), ["Previous", "Next"])
        let last = try await dispatcher.reply(ParsedCommand("/kill_session --page 999"), ack: { _ in })
        XCTAssertTrue(last.text.contains("Page 3 of 3"))
        let buttons = [first, second, last].flatMap { $0.buttons.flatMap { $0 } }
        XCTAssertTrue(buttons.allSatisfy { $0.data.utf8.count <= BotReply.maxButtonData })
        XCTAssertTrue(buttons.contains { $0.data == "/kill_session claude/shared" })
        XCTAssertFalse(buttons.contains { $0.data.contains("mine") }, "herd did not start this session")
        for name in ["claude-mine", "codex/shared", "missing"] {
            do { _ = try await dispatcher.reply(ParsedCommand("/kill_session " + name), ack: { _ in }); XCTFail(name) }
            catch { XCTAssertTrue(String(describing: error).contains("No matching agent session"), "\(error)") }
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "kill-session" })
        for name in ["claude/shared", "s01", "s02-codex"] { _ = try await dispatcher.reply(ParsedCommand("/kill_session " + name), ack: { _ in }) }
        XCTAssertEqual(runner.calls.filter { $0.arguments.first == "kill-session" }.map(\.arguments), ["shared-claude", "s01-codex", "s02-codex"].map { ["kill-session", "-t", "=" + $0] })
        for invalid in ["/kill_session --page 0", "/kill_session --page -1", "/kill_session --page nope", "/kill_session --page 1 extra", "/kill_session codex/../x"] {
            do { _ = try await dispatcher.reply(ParsedCommand(invalid), ack: { _ in }); XCTFail(invalid) } catch {}
        }
        runner.respond = { _ in ProcessResult(status: 1, output: "") }
        let empty = try await dispatcher.reply(ParsedCommand("/kill_session"), ack: { _ in })
        XCTAssertEqual(empty.text, "No agent sessions running.")
        let kills = runner.calls.filter { $0.arguments.first == "kill-session" }.count
        do { _ = try await dispatcher.reply(ParsedCommand("/kill_session claude/shared"), ack: { _ in }); XCTFail() }
        catch { XCTAssertTrue(String(describing: error).contains("already ended")) }
        XCTAssertEqual(runner.calls.filter { $0.arguments.first == "kill-session" }.count, kills)
    }
    func testRestartsAreNotAvailableThroughTheBot() async throws {
        let runner = RecordingRunner()
        let settings = try Settings.parse("")
        try AuthRestart(paths: paths, settings: settings).remember(.init(host: "mini.local", user: "admin", passwordSecret: "machines::MINI"))
        let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: runner)
        for command in ["/authrestart", "/authrestart mini.local"] {
            let reply = try await dispatcher.reply(ParsedCommand(command), ack: { _ in })
            XCTAssertTrue(reply.text.contains("Unknown command"))
            XCTAssertTrue(reply.buttons.isEmpty)
        }
        XCTAssertTrue(runner.calls.isEmpty)
    }
    func testNewSessionRequiresAKnownAgent() throws {
        let command = try XCTUnwrap(Command.all.first { $0.name == "new session" })
        XCTAssertEqual(try command.parse(["--agent", "claude"]).operands, [])
        let full = try command.parse(["~/my project", "--agent", "codex", "--name", "fix"])
        XCTAssertEqual([full["--agent"], full.operands.first, full["--name"]], ["codex", "~/my project", "fix"])
        for refused in [[], ["/tmp"], ["--agent"], ["--agent", "other", "/tmp"], ["--agent", "claude", "/tmp", "a"], ["--agent", "claude", "--force"]] {
            XCTAssertThrowsError(try command.parse(refused)) { XCTAssertTrue(String(describing: $0).contains("--agent claude|codex")) }
        }
        XCTAssertEqual(command.options[0].choices, Sessions.agents)
    }
    func testTerminalAcceptsAnyDirectory() throws {
        let sessions = try sessions()
        let folder = directory.appendingPathComponent("any folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try atomicWrite("x", to: directory.appendingPathComponent("file"))
        let expected = folder.resolvingSymlinksInPath().standardizedFileURL.path
        for path in ["~/any folder", folder.path, folder.path + "/../any folder/"] { XCTAssertEqual(try sessions.directory(path).path, expected) }
        XCTAssertEqual(sessions.abbreviated(paths.home.path + "/x"), "~/x")
        XCTAssertEqual(sessions.abbreviated(paths.home.path + "x"), paths.home.path + "x")
        for path in ["", "~/missing", directory.path + "/file"] { XCTAssertThrowsError(try sessions.directory(path), path) }
    }
    func testFolderChoicesAreThatAgentsTrustedFoldersAnywhere() throws {
        let inside = try project("Owner/A"), other = try project("Owner/B"), hidden = try project("Owner/A/.claude/worktrees/x")
        let outside = directory.appendingPathComponent("elsewhere")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try trust("claude", [inside, outside, hidden, directory.appendingPathComponent("deleted")])
        try trust("codex", [other])
        let sessions = try sessions()
        let choices = sessions.trustedDirectories("claude")
        XCTAssertEqual(choices.count, 2, "\(choices)")
        XCTAssertEqual(Set(try choices.map { try sessions.directory($0).path }), Set([inside, outside].map { $0.resolvingSymlinksInPath().standardizedFileURL.path }))
        let pipe = Pipe()
        XCTAssertThrowsError(try sessions.chooseDirectory("codex", input: pipe.fileHandleForReading.fileDescriptor)) {
            XCTAssertTrue(String(describing: $0).contains("Owner/B"))
            XCTAssertFalse(String(describing: $0).contains("Owner/A"))
        }
    }
    func testAttendedSessionWaitsAtTheTrustPromptWithoutAnsweringIt() async throws {
        let folder = try project("Owner/New")
        let runner = RecordingRunner()
        runner.respond = { invocation in
            switch invocation.arguments.first {
            case "has-session", "list-sessions": return ProcessResult(status: 1, output: "")
            case "capture-pane": return ProcessResult(status: 0, output: "Do you trust the files in this folder?")
            case "display-message": return ProcessResult(status: 0, output: "0")
            default: return ProcessResult(status: 0, output: "")
            }
        }
        var sessions = Sessions(paths: paths, settings: try Settings.parse("remote_control: {worktree: always}"), runner: runner)
        sessions.environment = ["HERDOFMACS_RC_STARTUP_WAIT": "1"]
        let reply = try await sessions.start(agent: "claude", directory: folder, label: "~/new", requestedName: "first", attended: true, ack: { _ in })
        XCTAssertTrue(reply.text.contains("tmux attach -t first-claude"), reply.text)
        let launch = try XCTUnwrap(runner.calls.first { $0.arguments.first == "new-session" })
        XCTAssertTrue(launch.disclaim, "Agents must not get the app's macOS permissions")
        XCTAssertFalse(launch.arguments.contains("--worktree"))
        XCTAssertFalse(runner.calls.contains { ["kill-session", "send-keys"].contains($0.arguments.first) })
    }
    func testHelpAlignsEveryDescription() {
        let plain: Application.Paint = { text, _ in text }
        let lines = Application.help(Command.all, plain).components(separatedBy: "\n")
        XCTAssertEqual(lines[0], Application.version)
        XCTAssertEqual(lines[1], "Usage: herd <command> [options]")
        for command in Command.all {
            XCTAssertTrue(lines.contains { $0.hasPrefix("  " + command.verb) }, command.verb)
            XCTAssertTrue(command.noun.isEmpty || lines.joined().contains(command.noun), command.noun)
            let own = Application.help(for: [command], plain).components(separatedBy: "\n")
            XCTAssertTrue(own.contains { $0.dropFirst(33).hasPrefix(command.text.components(separatedBy: " ")[0]) }, "Not in column 33: \(command.text)")
            for line in own { XCTAssertLessThanOrEqual(line.count, 80, line) }
        }
        for line in lines { XCTAssertLessThanOrEqual(line.count, 80, line) }
    }
    func testHelpColorsCommandsOptionsAndArguments() {
        let help = Application.help(for: Command.all) { "{\($1):\($0)}" }
        for expected in ["{36:get} {36:history} [{32:N}]", "{36:connect} [{36:machine}] [{32:user@}]{32:host}",
                         "{36:new} {36:session} {33:--agent} {32:claude}|{32:codex} [{33:--name} {32:name}]"] {
            XCTAssertTrue(help.contains(expected), expected)
        }
    }
    func testCommandsAreFoundByVerbAndNoun() throws {
        func name(_ line: String) -> String? {
            guard case .command(let command, let rest) = Command.match(line.components(separatedBy: " ")) else { return nil }
            return ([command.name] + rest).joined(separator: " ")
        }
        for command in Command.all {
            XCTAssertEqual(name(command.name), command.name)
            if command.verb != "get" { XCTAssertEqual(name(command.telegramName), command.name) }
            XCTAssertEqual(ParsedCommand("/" + command.telegramName).inTerminal?.name, command.name)
            for noun in command.nounSpellings where !noun.isEmpty { XCTAssertEqual(name("\(command.verb) \(noun)"), command.name) }
        }
        for (typed, expected) in ["list s": "list sessions", "list-sessions": "list sessions", "kill s claude/x": "kill session claude/x", "list dir": "list directories",
                                  "connect admin@mini": "connect machine admin@mini", "connect s work": "connect session work", "reboot mini": "reboot machine mini"] {
            XCTAssertEqual(name(typed), expected, typed)
        }
        for verb in ["get", "list", "new", "reboot", "connect"] {
            guard case .verb(let commands) = Command.match([verb], offered: Command.all) else { XCTFail(verb); continue }
            XCTAssertTrue(commands.allSatisfy { $0.verb == verb })
        }
        for typed in ["--uninstall", "-install", "__uninstall", "uninstall-", "-", "", "list-", "-list-sessions"] { XCTAssertNil(name(typed), typed) }
        for (typed, verb) in ["status": "", "attach-session": "", "sessions": "", "read": "get", "list everything": "list"] {
            guard case .unknown(_, let suggestions) = Command.match(typed.components(separatedBy: " "), offered: Command.all) else { XCTFail(typed); continue }
            XCTAssertEqual(suggestions.map(\.name), Command.all.filter { $0.verb == verb }.map(\.name), typed)
        }
    }
    func testLinuxOffersOnlyWhatWorksThere() throws {
        let plain: Application.Paint = { text, _ in text }, hidden = Command.all.filter { command in !Command.linux.contains { $0.name == command.name } }
        XCTAssertEqual(Command.linux.count, 13)
        let texts = [Application.help(Command.linux, plain), Application.help(for: Command.linux, plain)] + (try ["bash", "zsh", "fish"].map { try Completions.script($0, for: Command.linux) })
        for text in texts {
            for word in ["Telegram", "tempwatch", "thermals", "credentials", "outdated", "Screen Sharing"] { XCTAssertFalse(text.contains(word), "\(word) in \(text)") }
        }
        for command in hidden { XCTAssertFalse(texts[1].contains("herd \(command.name)") || texts[1].contains("  \(command.name) "), command.name) }
        guard case .verb(let list) = Command.match(["list"], offered: Command.linux), case .verb(let read) = Command.match(["get"], offered: Command.linux),
              case .unknown(_, let suggestions) = Command.match(["list", "everything"], offered: Command.linux) else { return XCTFail() }
        XCTAssertEqual(list.map(\.name), ["list sessions", "list machines"])
        XCTAssertEqual(read.map(\.name), [])
        XCTAssertEqual(suggestions.map(\.name), ["list sessions", "list machines"])
        // Still found, so that it can say that it needs a Mac.
        guard case .command(let status, _) = Command.match(["get", "status"], offered: Command.linux) else { return XCTFail() }
        XCTAssertEqual(status.name, "get status")
    }
    func testApplicationRefusesIncompleteCommandsAndShowsTheirHelp() async throws {
        for (arguments, expected) in [(["new", "session"], "Missing --agent claude|codex"), (["add", "machine", "--dry-run"], "Missing user@host"), (["list", "everything"], "list sessions"), (["sessions"], "Run herd help"),
                                      (["uninstall", "--force"], "Unknown option: --force"), (["check", "config", "now"], "Unexpected argument: now"),
                                      (["read", "status"], "now herd get status"), (["read_update_log"], "herd get update-log"), (["read"], "now herd get"), (["print", "completions", "zsh"], "now herd completions"),
                                      (["repair", "config"], "now herd check config --repair")] {
            do { _ = try await Application.run(arguments: arguments, executableName: "herd"); XCTFail("\(arguments)") }
            catch { XCTAssertTrue(error is UsageError && String(describing: error).contains(expected), "\(error)") }
        }
        for arguments in [[], ["help"], ["help", "list"], ["list"], ["reboot"], ["new", "session", "--help"], ["version"]] {
            let status = try await Application.run(arguments: arguments, executableName: "herd")
            XCTAssertEqual(status, 0, "\(arguments)")
        }
    }
    /// Telegram and the CLI have the same commands and options, apart from the ones listed here.
    func testRestartBotLeavesTheBotAloneWhileItsKeyIsLocked() throws {
        let runner = RecordingRunner(), settings = try Settings.parse("{}"), job = "gui/\(getuid())/com.herdofmacs.bot"
        func restart(_ settings: Settings, readSecrets: () throws -> Void = {}) throws -> String { try Application.restartBot(settings, runner, readSecrets: readSecrets) }
        XCTAssertThrowsError(try restart(settings) { throw VitalsError("Cannot access GPG key A; run `herd unlock credentials` in a terminal.") }) {
            XCTAssertEqual("\($0)", "The bot was not restarted. Cannot access GPG key A; run `herd unlock credentials` in a terminal.")
        }
        XCTAssertThrowsError(try restart(try Settings.parse("telegram: {role: notifier}"))) { XCTAssertTrue("\($0)".contains("runs no bot"), "\($0)") }
        XCTAssertTrue(runner.calls.isEmpty, "\(runner.calls)")
        XCTAssertTrue(try restart(settings).contains("The bot restarts"))
        XCTAssertEqual(runner.calls.map(\.arguments), [["print", job], ["kickstart", "-k", job]])
        runner.respond = { _ in ProcessResult(status: 113, output: "Could not find service") }
        XCTAssertThrowsError(try restart(settings)) { XCTAssertTrue("\($0)".contains("herd install"), "\($0)") }
    }
    func testTelegramAndTheCLIHaveTheSameCommands() throws {
        let terminalOnly: Set = [
            "get temps",                                               // JSON for scripts
            "get logs",                                                 // For a terminal; alerts and /status tell what is wrong
            "check config", "check credentials", "check permissions", "install", "uninstall", // Setup, and the bot needs it to work
            "unlock credentials",                                       // GPG asks for the passphrase on the Mac
            "restart bot",                                              // A bot that does not come back cannot say why
            "run healthcheck", "run tempwatch", "run compact", "run bot", // Jobs that launchd runs
            "run command",                                              // Runs these commands in a terminal
            "connect machine", "connect session",                       // Open a window or a terminal
            "list machines",                                            // They are for those two
            "add machine", "reboot machine", "remove machine",           // Never in Telegram: a restarted Mac can stop at FileVault
            "completions",                                        // For a shell; Telegram has its menu
            "version",                                                  // /vitals shows it
        ]
        let terminalOnlyOptions = ["--all", "--machine", "--dry-run", "--no-notify", "--app"]
        XCTAssertEqual(Set(Command.all.map(\.telegramName)).subtracting(BotCommand.all.map(\.name)), Set(Command.all.filter { terminalOnly.contains($0.name) }.map(\.telegramName)))
        XCTAssertEqual(Set(BotCommand.all.map(\.name)).subtracting(Command.all.map(\.telegramName)), [])
        for command in BotCommand.all {
            XCTAssertNotNil(command.name.range(of: "^[a-z0-9_]{1,32}$", options: .regularExpression), command.name)
            let same = try XCTUnwrap(ParsedCommand(command.name).inTerminal, command.name)
            for option in same.options where !terminalOnlyOptions.contains(option.name) { XCTAssertTrue(command.arguments.contains(option.name), "\(command.name) \(option.name)") }
            XCTAssertEqual(command.arguments.isEmpty, same.operands.isEmpty || command.name == "help" || command.name == "remove_client", command.name)
        }
        let help = Application.help(for: Command.all) { text, _ in text }
        for command in Command.all { XCTAssertTrue(help.contains(command.name) || command.nounIsOptional, command.name) }
    }
    func testAVerbAloneOffersItsCommands() async throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for (typed, expected) in ["/new": ["/new_session"], "/list": ["/list_outdated", "/list_sessions", "/list_directories", "/list_clients"]] {
            let reply = try await dispatcher.reply(ParsedCommand(typed), ack: { _ in })
            XCTAssertEqual(reply.buttons.map { $0[0].data }, expected, typed)
        }
        // A button would drop the words after the command, and run an update for a dry run.
        for (typed, expected) in ["/run --dry-run": "/run_update", "/read_status": "now /status.", "/read-update-log": "now /update_log.", "/read history 3": "now /history.", "/read": "/status, /vitals", "/read_temps": "/status, /vitals", "/update": "Unknown command", "/list_machines": "send /list_clients", "/remove_machine mini": "send /remove_client", "/new_session_claude Owner/A": "Unknown command"] {
            let reply = try await dispatcher.reply(ParsedCommand(typed), ack: { _ in })
            XCTAssertTrue(reply.text.contains(expected) && reply.buttons.isEmpty, "\(typed): \(reply)")
        }
        for typed in ["/reboot mini", "/connect s", "/install", "/run_command run_update"] {
            let reply = try await dispatcher.reply(ParsedCommand(typed), ack: { _ in })
            XCTAssertTrue(reply.text.contains("only in a terminal") && reply.buttons.isEmpty, "\(typed): \(reply.text)")
        }
    }
    func testButtonsPrintAsCommandsInTheTerminal() {
        let reply = BotReply(text: "Pick", buttons: [[.init(text: "x", data: "/new_s --agent claude Owner/my_repo")], [.init(text: "Next", data: "/kill_session --page 2")]])
        XCTAssertEqual(reply.plain, "Pick\n  herd run command new_session --agent claude Owner/my_repo  # x\n  herd run command kill_session --page 2  # Next")
        let named = BotReply(text: "Remove which Mac?", buttons: [[.init(text: "laptop", data: "/remove_client nABC123CNTRL")], [.init(text: "Claude: fix", data: "/kill_session claude/fix")]])
        XCTAssertEqual(named.plain, "Remove which Mac?\n  herd remove client nABC123CNTRL  # laptop\n  herd kill session claude/fix")
    }
    func testFolderPickerPaginates() async throws {
        try trust("claude", try (0..<10).map { try project("Owner/Repo\($0)") })
        let settings = try Settings.parse("remote_control: {projects_dir: '\(directory.path)/projects'}")
        let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: RecordingRunner())
        let first = try await dispatcher.reply(ParsedCommand("/new_session --agent claude"), ack: { _ in })
        XCTAssertEqual(first.buttons.count, 9)
        let next = try await dispatcher.reply(ParsedCommand(first.buttons.last!.first!.data), ack: { _ in })
        XCTAssertTrue(next.text.contains("Page 2 of 2"))
        let name = String(repeating: "n", count: 40)
        let long = try await dispatcher.reply(ParsedCommand("/new_session --agent claude --name \(name)"), ack: { _ in })
        XCTAssertTrue(long.buttons.joined().allSatisfy { $0.data.utf8.count <= BotReply.maxButtonData }, "\(long.buttons)")
        XCTAssertTrue(long.text.contains("Next: type /new_session --agent claude --name \(name) --page 2"), long.text)
        XCTAssertEqual(next.buttons.count, 3)
    }
    func testCodexRequiresAnExistingAppServer() async throws {
        try trust("codex", [try project("Owner/Repo")])
        for result in [ProcessResult(status: 0, output: #"{"status":"stopped"}"#),
                       ProcessResult(status: 0, output: "invalid"),
                       ProcessResult(status: 0, output: #"{"status":"running"}"#),
                       ProcessResult(status: 1, output: runningServer)] {
            let runner = RecordingRunner()
            runner.respond = { invocation in
                if invocation.arguments == ["app-server", "daemon", "version"] { return result }
                return ProcessResult(status: invocation.arguments.first == "has-session" ? 1 : 0, output: "")
            }
            let dispatcher = CommandDispatcher(paths: paths, settings: try sessions().settings, runner: runner)
            do { _ = try await dispatcher.reply(ParsedCommand("/new_session --agent codex Owner/Repo --name test"), ack: { _ in }); XCTFail() }
            catch { XCTAssertTrue(String(describing: error).contains("app-server"), "\(error)") }
            let codex = runner.calls.filter { $0.executable == dispatcher.sessions.binary("codex") }
            XCTAssertEqual(codex.map(\.arguments), [["app-server", "daemon", "version"]])
            XCTAssertFalse(runner.calls.contains { $0.arguments.first == "new-session" })
        }
    }
    func testCodexRefusesUnreachableOrDisconnectedRemoteControl() async throws {
        try trust("codex", [try project("Owner/Repo")])
        let runner = RecordingRunner()
        runner.respond = { [runningServer] invocation in
            if invocation.arguments.last == "version" { return ProcessResult(status: 0, output: runningServer) }
            return ProcessResult(status: invocation.arguments.first == "has-session" ? 1 : 0, output: "")
        }
        var sessions = try sessions(runner: runner)
        for state in ["disabled", "connecting", "errored", "unknown", "failure"] {
            sessions.codexRequest = { _, _, _ in
                if state == "failure" { throw VitalsError("private diagnostic") }
                return ["status": state]
            }
            do {
                _ = try await sessions.start(agent: "codex", project: "Owner/Repo", requestedName: "test", ack: { _ in })
                XCTFail(state)
            } catch {
                XCTAssertTrue(String(describing: error).contains("Remote Control"))
                XCTAssertFalse(String(describing: error).contains("private diagnostic"))
            }
        }
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "new-session" })
    }
    #if os(macOS)
    func testCodexStatusReadsOnlyTheRequestedReplyOverTheUnixSocket() async throws {
        let socket = "/private/tmp/herd-\(UUID().uuidString).sock"
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: socket)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        let listener = try NWListener(using: parameters)
        let ready = expectation(description: "Listening on the private test socket")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { connection in
            @Sendable func send(_ text: String) {
                let context = NWConnection.ContentContext(identifier: "rpc", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
                connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
            }
            @Sendable func receive(_ methods: ArraySlice<String>) {
                guard let method = methods.first else { return }
                connection.receiveMessage { data, _, _, _ in
                    guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                        XCTFail("Expected a JSON request")
                        return
                    }
                    XCTAssertEqual(json["method"] as? String, method)
                    if method == "initialize" { send(#"{"id":1,"result":{}}"#) }
                    if method == "remoteControl/status/read" {
                        send(#"{"method":"remoteControl/status/changed","params":{"status":"connected"}}"#)
                        send(#"{"id":2,"result":{"status":"disabled"}}"#)
                    }
                    receive(methods.dropFirst())
                }
            }
            connection.start(queue: .global())
            receive(["initialize", "initialized", "remoteControl/status/read"])
        }
        listener.start(queue: .global())
        defer { listener.cancel(); try? FileManager.default.removeItem(atPath: socket) }
        await fulfillment(of: [ready], timeout: 3)
        let result = try await CodexRemoteControl.request(socket, "remoteControl/status/read", [:])
        XCTAssertEqual(result["status"] as? String, "disabled")
    }
    #endif
    func testPairingCodesAreNotAvailableThroughTheBot() async throws {
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: try sessions().settings, runner: runner)
        let reply = try await dispatcher.reply(ParsedCommand("/codex_pair"), ack: { _ in })
        XCTAssertTrue(reply.text.contains("Unknown command"))
        XCTAssertTrue(runner.calls.isEmpty)
    }
    func testDisabledRemoteControlRefusesSessionPickersAndLaunches() async throws {
        let settings = try Settings.parse("remote_control: {enabled: false}")
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: runner)
        for command in ["/new_session", "/new_session --agent claude", "/new_session --agent claude Owner/Repo", "/new_session --agent codex", "/new_session --agent codex Owner/Repo"] {
            do { _ = try await dispatcher.reply(ParsedCommand(command), ack: { _ in XCTFail() }); XCTFail(command) }
            catch { XCTAssertTrue(String(describing: error).contains("disabled"), "\(command): \(error)") }
        }
        XCTAssertTrue(runner.calls.isEmpty)
        let reply = try await dispatcher.reply(ParsedCommand("/list_sessions"), ack: { _ in })
        XCTAssertTrue(reply.text.contains("No agent sessions"))
    }
    func testProjectResolutionRejectsTraversalAndSymlinkEscape() throws {
        let project = directory.appendingPathComponent("projects/Owner/Repo")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        let sessions = try sessions()
        XCTAssertEqual(try sessions.resolve("owner/repo").path, project.resolvingSymlinksInPath().path)
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("projects/Owner/Escape"), withDestinationURL: directory)
        for input in ["Owner/../Repo", "/Owner/Repo", "Owner/./Repo", "Owner/Repo;touch", "Owner/Escape"] {
            XCTAssertThrowsError(try sessions.resolve(input), input)
        }
    }
    func testAgentLaunchKeepsDefaultPermissionsAndArgumentBoundaries() async throws {
        try trust("claude", [try project("Owner/Repo")])
        let runner = RecordingRunner()
        runner.respond = { invocation in
            let missing = invocation.arguments.first == "has-session" || invocation.arguments.first == "list-sessions"
            return ProcessResult(status: missing ? 1 : 0, output: "")
        }
        let response = try await sessions(runner: runner).start(agent: "claude", project: "Owner/Repo", requestedName: "safe-name", ack: { _ in })
        XCTAssertEqual(response.blocks.map(\.html).joined().components(separatedBy: "\n")[0], "Started claude session <code>safe-name</code> in Owner/Repo.")
        let launch = try XCTUnwrap(runner.calls.first { $0.arguments.first == "new-session" })
        XCTAssertTrue(launch.disclaim, "Agents must not get the app's macOS permissions")
        let rc = try XCTUnwrap(launch.arguments.firstIndex(of: "--rc"))
        XCTAssertEqual(Array(launch.arguments[(rc - 2)...].prefix(4)), ["--name", "safe-name", "--rc", "safe-name"])
        XCTAssertEqual(Array(launch.arguments.prefix(4)), ["new-session", "-d", "-s", "safe-name-claude"])
        XCTAssertFalse(launch.arguments.contains("--worktree"))
        XCTAssertFalse(launch.arguments.contains { $0.contains("dangerously") || $0.contains("permission-mode") || $0.contains("ask-for-approval") })
    }
    func testCodexLaunchConnectsToLocalAppServer() async throws {
        let folder = try project("Owner/Repo")
        try trust("codex", [folder])
        let runner = RecordingRunner()
        runner.respond = { [runningServer] invocation in
            if invocation.arguments == ["app-server", "daemon", "version"] {
                return ProcessResult(status: 0, output: runningServer)
            }
            let missing = invocation.arguments.first == "has-session" || invocation.arguments.first == "list-sessions"
            return ProcessResult(status: missing ? 1 : 0, output: "")
        }
        _ = try await sessions(runner: runner).start(agent: "codex", project: "Owner/Repo", requestedName: "remote-test", ack: { _ in })
        let launch = try XCTUnwrap(runner.calls.first { $0.arguments.first == "new-session" })
        XCTAssertTrue(launch.disclaim, "Agents must not get the app's macOS permissions")
        XCTAssertEqual(runner.calls.filter { $0.executable == (try? self.sessions().binary("codex")) }.map(\.arguments), [["app-server", "daemon", "version"]])
        let remote = try XCTUnwrap(launch.arguments.firstIndex(of: "--remote"))
        XCTAssertEqual(Array(launch.arguments[remote...].prefix(4)), ["--remote", "unix:///tmp/test codex.sock", "-C", folder.path])
        XCTAssertFalse(launch.arguments.contains("--worktree"))
        XCTAssertFalse(launch.arguments.contains { $0.contains("dangerously") || $0.contains("ask-for-approval") })
    }
    func testGeneratedNamesGrowOnlyWhileTheShorterOneIsTaken() async throws {
        try trust("claude", [try project("Owner/jazzy-fish")])
        let runner = RecordingRunner()
        // A Codex session has the second name.
        runner.respond = { invocation in
            let missing = invocation.arguments.first == "list-sessions" || (invocation.arguments.first == "has-session" && invocation.arguments.last != "=jazzy-fish-1230-17-codex")
            return ProcessResult(status: missing ? 1 : 0, output: "")
        }
        var sessions = try sessions(runner: runner)
        let formatter = DateFormatter(); formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        func start(_ time: String) async throws {
            let date = try XCTUnwrap(formatter.date(from: time))
            sessions.now = { date }
            _ = try await sessions.start(agent: "claude", project: "Owner/jazzy-fish", requestedName: nil, ack: { _ in })
        }
        for time in ["2026-12-30 17:28:51", "2026-12-30 17:28:51", "2026-12-30 17:28:51", "2026-12-30 17:28:52", "2026-12-31 09:00:00"] { try await start(time) }
        let names = runner.calls.filter { $0.arguments.first == "new-session" }.map { $0.arguments[3].replacingOccurrences(of: "-claude", with: "") }
        XCTAssertEqual(names, ["jazzy-fish-1230", "jazzy-fish-1230-1728", "jazzy-fish-1230-172851", "jazzy-fish-1230-172852", "jazzy-fish-1231"])
        try await start("2026-12-31 09:00:00"); try await start("2026-12-31 09:00:00"); try await start("2026-12-31 09:00:00")
        do { try await start("2026-12-31 09:00:00"); XCTFail("Only one session per second") }
        catch { XCTAssertTrue(String(describing: error).contains("less than a second ago"), "\(error)") }
    }
    func testCodexSessionIsNamedAndListedWithoutStartingATurn() async throws {
        let folder = try project("Owner/Repo")
        try trust("codex", [folder])
        let runner = RecordingRunner()
        runner.respond = { [runningServer] invocation in
            switch invocation.arguments.first {
            case "has-session", "list-sessions": return ProcessResult(status: 1, output: "")
            case "app-server": return ProcessResult(status: 0, output: runningServer)
            default: return ProcessResult(status: 0, output: "")
            }
        }
        // Loaded before the launch, opened by this launch, and opened elsewhere at the same time.
        let folders = ["old": folder.path, "new": folder.path, "other": "/elsewhere"]
        for (loaded, listed) in [(["old", "new", "other"], true), (["old", "other"], false)] {
            var sessions = try sessions(runner: runner), requests: [String] = []
            sessions.codexRequest = { _, method, params in
                let id = params["threadId"] as? String ?? ""
                switch method {
                case "remoteControl/status/read": return ["status": "connected"]
                case "thread/loaded/list": return ["data": runner.calls.contains { $0.arguments.first == "new-session" } ? loaded : ["old"]]
                case "thread/read": return ["thread": ["cwd": folders[id] ?? ""]]
                default:
                    requests.append([method, id, params["name"] ?? params["status"] ?? ""].map { "\($0)" }.joined(separator: " "))
                    return [:]
                }
            }
            runner.calls.removeAll()
            let reply = try await sessions.start(agent: "codex", project: "Owner/Repo", requestedName: "first", ack: { _ in })
            XCTAssertEqual(requests, listed ? ["thread/name/set new first", "thread/goal/set new paused", "thread/goal/clear new "] : [])
            XCTAssertTrue(reply.text.hasSuffix(listed ? "Open it from the Codex app." : "tmux attach -t first-codex"), reply.text)
        }
    }
    func testCodexWorktreeLaunchOmitsRemote() async throws {
        // Codex refuses `--worktree` together with `--remote`.
        let folder = try project("Owner/Repo")
        try trust("codex", [folder])
        for mode in ["always", "named"] {
            let runner = RecordingRunner()
            runner.respond = { [runningServer] invocation in
                switch invocation.arguments.first {
                case "has-session", "list-sessions": return ProcessResult(status: 1, output: "")
                case "app-server": return ProcessResult(status: 0, output: runningServer)
                default: return ProcessResult(status: 0, output: "")
                }
            }
            let base = try sessions(runner: runner)
            var sessions = Sessions(paths: paths, settings: try Settings.parse("remote_control: {projects_dir: '\(directory.path)/projects', worktree: \(mode)}"), runner: runner)
            sessions.environment = base.environment
            sessions.codexRequest = base.codexRequest
            _ = try await sessions.start(agent: "codex", project: "Owner/Repo", requestedName: "worktree-test", ack: { _ in })
            XCTAssertTrue(runner.calls.contains { $0.arguments == ["app-server", "daemon", "version"] }, "The server check must stay")
            let launch = try XCTUnwrap(runner.calls.first { $0.arguments.first == "new-session" })
            let codex = try XCTUnwrap(launch.arguments.firstIndex(of: sessions.binary("codex")))
            XCTAssertEqual(Array(launch.arguments[codex...].dropFirst().prefix(4)), ["-C", folder.path, "--worktree", ";"], mode)
        }
    }
    func testJobsNeedRunButTheirLinksDoNot() async throws {
        #if os(macOS)
        for job in Installer.jobs {
            let status = try await Application.run(arguments: ["--help"], executableName: "herd-" + job)
            XCTAssertEqual(status, 0, job)
        }
        #endif
        for arguments in Installer.jobs.map({ [$0, "--help"] }) + [["permissions", "--probe"]] {
            do { _ = try await Application.run(arguments: arguments, executableName: "herd"); XCTFail("\(arguments)") }
            catch { XCTAssertTrue(error is UsageError && "\(error)".contains("Unknown command: \(arguments[0])"), "\(error)") }
        }
    }
    func testPlistsUseNativeCLIAndKeepSchedules() throws {
        let installer = Installer(paths: paths, settings: try Settings.parse("update: {schedule: {weekday: 3, hour: 2, minute: 15}}"), runner: RecordingRunner(), dryRun: true)
        for job in installer.jobs {
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: installer.plist(job), format: nil) as? [String: Any])
            XCTAssertEqual(plist["ProgramArguments"] as? [String], [paths.home.path + "/.local/bin/herd", "run", job])
            XCTAssertEqual(plist["Label"] as? String, "com.herdofmacs." + job)
            for key in ["StandardOutPath", "StandardErrorPath"] { XCTAssertEqual(plist[key] as? String, JobLog.path(home: paths.home, installing: true)) }
            XCTAssertEqual((plist["EnvironmentVariables"] as? [String: String])?[JobLog.variable], job)
            if job == "healthcheck" { XCTAssertEqual(plist["StartInterval"] as? Int, 60) }
            if job == "compact" { XCTAssertEqual(plist["StartCalendarInterval"] as? [String: Int], ["Hour": 3, "Minute": 15]) }
            if job == "update" { XCTAssertEqual(plist["StartCalendarInterval"] as? [String: Int], ["Weekday": 3, "Hour": 2, "Minute": 15]) }
        }
    }
    func testCodexTrustPromptStopsTheSessionWithoutAnsweringIt() async throws {
        // Trusted on record, but the agent still prompts (e.g. the record is stale).
        try trust("codex", [try project("Owner/Repo")])
        let runner = RecordingRunner()
        runner.respond = { [runningServer] invocation in
            switch invocation.arguments.first {
            case "has-session", "list-sessions": return ProcessResult(status: 1, output: "")
            case "app-server": return ProcessResult(status: 0, output: runningServer)
            case "capture-pane": return ProcessResult(status: 0, output: "Do you trust the contents of this directory?")
            case "display-message": return ProcessResult(status: 0, output: "0")
            default: return ProcessResult(status: 0, output: "")
            }
        }
        var sessions = try sessions(runner: runner)
        sessions.environment["HERDOFMACS_RC_STARTUP_WAIT"] = "1"
        do { _ = try await sessions.start(agent: "codex", project: "Owner/Repo", requestedName: "trust-test", ack: { _ in }); XCTFail("Trust prompt must fail") }
        catch { XCTAssertTrue(String(describing: error).contains("Trust the folder")) }
        XCTAssertTrue(runner.calls.contains { $0.arguments == ["kill-session", "-t", "=trust-test-codex"] })
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "send-keys" })
    }
    func testDryRunHasNoFilesystemOrMutatingProcessEffects() throws {
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 1, output: "not installed") }
        try Installer(paths: paths, settings: Settings.parse("features: {prevent_sleep: true}"), runner: runner, dryRun: true).run()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
        XCTAssertFalse(runner.calls.contains { $0.arguments.contains("bootstrap") || $0.arguments.contains("install") || $0.arguments.contains("bootout") })
    }
    func testInstallerRerunPreservesConfigAndLoadedJobsWithoutMigratingSecrets() throws {
        let runner = RecordingRunner()
        var loaded = Set<String>()
        runner.respond = { invocation in
            if invocation.executable == "launchctl" {
                if invocation.arguments.first == "print" {
                    let label = invocation.arguments.last!.split(separator: "/").last.map(String.init)!
                    return ProcessResult(status: loaded.contains(label) ? 0 : 1, output: "")
                }
                if invocation.arguments.first == "bootstrap" {
                    loaded.insert(URL(fileURLWithPath: invocation.arguments.last!).deletingPathExtension().lastPathComponent)
                }
            }
            return ProcessResult(status: 0, output: "")
        }
        try atomicWrite("machine_name: Custom Mac\n", to: paths.config.appendingPathComponent("config.yaml"))
        try atomicWrite("TELEGRAM_TOKEN=123:abc\nTELEGRAM_CHAT_ID=42\n", to: paths.home.appendingPathComponent(".config/healthcheck-secrets"))
        let installer = Installer(paths: paths, settings: try Settings.load(paths), runner: runner, validatePlatform: {}, checkCredentials: { _, _ in })
        try installer.run()
        XCTAssertEqual(loaded.count, 5)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.config.appendingPathComponent("secrets").path))
        runner.calls = []
        try installer.run()
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "bootstrap" || $0.arguments.first == "bootout" })
        XCTAssertTrue(runner.calls.contains { $0.arguments.first == "kickstart" && $0.arguments.last!.hasSuffix(".bot") })
        XCTAssertEqual(readText(paths.config.appendingPathComponent("config.yaml")), "machine_name: Custom Mac\n")
        XCTAssertEqual(readText(paths.home.appendingPathComponent(".config/healthcheck-secrets")), "TELEGRAM_TOKEN=123:abc\nTELEGRAM_CHAT_ID=42\n")
        for name in ["herd", "apple-temps", "herd-bot"] {
            XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: paths.home.path + "/.local/bin/" + name), repository.path + "/bin/herd")
        }
    }
    func testUninstallRemovesOnlyThisInstallation() throws {
        let fm = FileManager.default
        // A checkout of its own: uninstalling deletes the built program.
        let checkout = directory.appendingPathComponent("checkout"), bin = directory.appendingPathComponent(".local/bin")
        let agents = directory.appendingPathComponent("Library/LaunchAgents")
        try atomicWrite("", to: checkout.appendingPathComponent("Package.swift"))
        try atomicWrite("program", to: checkout.appendingPathComponent("bin/herd"))
        try fm.createSymbolicLink(atPath: checkout.path + "/bin/apple-temps", withDestinationPath: "herd")
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        for name in ["herd", "apple-temps", "herd-bot"] {
            try fm.createSymbolicLink(atPath: bin.path + "/" + name, withDestinationPath: checkout.path + "/bin/herd")
        }
        try fm.createSymbolicLink(atPath: bin.path + "/herd-update", withDestinationPath: "/opt/other/bin/herd")
        func writeJob(_ job: String, program: String) throws {
            let data = try PropertyListSerialization.data(fromPropertyList: ["ProgramArguments": [program, job]], format: .xml, options: 0)
            try atomicWrite(String(decoding: data, as: UTF8.self), to: agents.appendingPathComponent("com.herdofmacs.\(job).plist"))
        }
        try writeJob("bot", program: bin.path + "/herd")
        try writeJob("compact", program: bin.path + "/herd")
        try writeJob("update", program: "/Applications/HerdOfMacs.app/Contents/Helpers/herd")
        try atomicWrite("vault", to: paths.config.appendingPathComponent("vault"))
        try atomicWrite("history", to: paths.data.appendingPathComponent("herdofmacs.db"))

        let runner = RecordingRunner()
        runner.respond = { call in ProcessResult(status: call.arguments.last!.hasSuffix(".compact") ? 1 : 0, output: "") }
        var installer = Installer(paths: try Paths(environment: ["HOME": directory.path], repository: repository),
                                  settings: try Settings.parse("{}"), runner: runner, dryRun: true)
        let before = try fm.subpathsOfDirectory(atPath: directory.path).sorted()
        try installer.uninstall()
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: directory.path).sorted(), before)
        XCTAssertFalse(runner.calls.contains { $0.arguments.first == "bootout" })

        installer.dryRun = false
        do {
            let update = try JobLock(paths.data.appendingPathComponent("update.lock"))
            XCTAssertThrowsError(try installer.uninstall()) { XCTAssertTrue("\($0)".contains("update is running")) }
            withExtendedLifetime(update) {}
        }
        XCTAssertTrue(fm.fileExists(atPath: bin.path + "/herd"))

        runner.calls = []
        try installer.uninstall()
        XCTAssertEqual(runner.calls.filter { $0.arguments.first == "bootout" }.map { $0.arguments[1] }, ["gui/\(getuid())/com.herdofmacs.bot"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: agents.path), ["com.herdofmacs.update.plist"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: bin.path), ["herd-update"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: checkout.path + "/bin"), [])
        XCTAssertEqual(readText(paths.config.appendingPathComponent("vault")), "vault")
        XCTAssertEqual(readText(paths.data.appendingPathComponent("herdofmacs.db")), "history")

        // `make install-bin` leaves a copy; another tool's `herd` stays.
        try atomicWrite("other tool", to: bin.appendingPathComponent("herd"))
        try installer.uninstall()
        XCTAssertTrue(fm.fileExists(atPath: bin.path + "/herd"))
        try atomicWrite("binary HERDOFMACS_CONFIG_DIR", to: bin.appendingPathComponent("herd"))
        try installer.uninstall()
        XCTAssertFalse(fm.fileExists(atPath: bin.path + "/herd"))

        // The Linux archive goes with the files it brought, and nothing else.
        let local = directory.appendingPathComponent(".local"), functions = local.appendingPathComponent("share/zsh/site-functions")
        let archive = Installer(paths: try Paths(environment: ["HOME": directory.path], repository: local.appendingPathComponent("lib/herdofmacs")),
                                settings: installer.settings, runner: runner, dryRun: false)
        try atomicWrite("binary HERDOFMACS_CONFIG_DIR", to: bin.appendingPathComponent("herd"))
        try atomicWrite("", to: local.appendingPathComponent("lib/herdofmacs/config.example.yaml"))
        try atomicWrite(Completions.script("zsh"), to: functions.appendingPathComponent("_herd"))
        try atomicWrite("", to: functions.appendingPathComponent("_other"))
        try archive.uninstall()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: functions.path), ["_other"])
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: local.path + "/lib"), [])
        XCTAssertFalse(fm.fileExists(atPath: bin.path + "/herd"))

        // A checkout in the same folder, and another tool's files under the same names, stay.
        for (file, text) in ["lib/herdofmacs/config.example.yaml": "", "lib/herdofmacs/Package.swift": "", "bin/herd": "other tool",
                             "share/zsh/site-functions/_herd": "#compdef herd\nother tool"] {
            try atomicWrite(text, to: local.appendingPathComponent(file))
        }
        let others = try fm.subpathsOfDirectory(atPath: local.path).sorted()
        try archive.uninstall()
        XCTAssertEqual(try fm.subpathsOfDirectory(atPath: local.path).sorted(), others)
    }
    func testInstallerWithoutTelegramNeedsNoSecretsAndRemovesTheBot() throws {
        let runner = RecordingRunner()
        var loaded = Set<String>()
        runner.respond = { call in
            let label = call.arguments.last?.split(separator: "/").last.map(String.init) ?? ""
            if call.arguments.first == "print" { return ProcessResult(status: loaded.contains(label) ? 0 : 1, output: "") }
            if call.arguments.first == "bootstrap" { loaded.insert(String(label.dropLast(6))) }
            if call.arguments.first == "bootout" { loaded.remove(label) }
            return ProcessResult(status: 0, output: "")
        }
        var installer = Installer(paths: paths, settings: try Settings.parse("{}"), runner: runner, validatePlatform: {}, checkCredentials: { _, _ in })
        try installer.run()
        XCTAssertTrue(loaded.contains("com.herdofmacs.bot"))

        installer.checkCredentials = { _, _ in throw VitalsError("missing") }
        XCTAssertThrowsError(try installer.run()) { XCTAssertTrue("\($0)".contains("telegram.enabled")) }
        installer = Installer(paths: paths, settings: try Settings.parse("telegram: {enabled: false}"), runner: runner,
                              validatePlatform: {}, checkCredentials: { _, _ in XCTFail("No secrets are needed") })
        try installer.run()
        XCTAssertEqual(loaded, ["com.herdofmacs.healthcheck", "com.herdofmacs.compact", "com.herdofmacs.tempwatch", "com.herdofmacs.update"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path + "/Library/LaunchAgents/com.herdofmacs.bot.plist"))
        XCTAssertTrue(try Telegram.notifier(paths, settings: installer.settings) is ConsoleMessenger)
    }
    func testInstallerMovesMacvitalsStateAndReplacesItsJobs() throws {
        let fm = FileManager.default
        let config = directory.appendingPathComponent(".config"), share = directory.appendingPathComponent(".local/share")
        let agents = directory.appendingPathComponent("Library/LaunchAgents"), bin = directory.appendingPathComponent(".local/bin")
        let oldPlist = agents.appendingPathComponent("com.mihaibojin.macvitals.bot.plist")
        try atomicWrite("machine_name: Custom Mac\n", to: config.appendingPathComponent("macvitals/config.yaml"))
        try atomicWrite("77", to: share.appendingPathComponent("macvitals/bot_offset"))
        try Database(share.appendingPathComponent("macvitals/macvitals.db"))
            .query("INSERT INTO update_runs (started_at,status,log_path,dry_run) VALUES ('then','OK','',0)")
        try atomicWrite("old", to: oldPlist)
        try atomicWrite("old", to: directory.appendingPathComponent("sudoers.d/macvitals"))
        try fm.createDirectory(at: bin, withIntermediateDirectories: true)
        try fm.createSymbolicLink(atPath: bin.path + "/macvitals-bot", withDestinationPath: "herd")

        // A new binary keeps reading the old state until the installer runs.
        paths = try Paths(environment: ["HOME": directory.path], repository: repository)
        XCTAssertEqual(paths.secretNamespace, "macvitals")
        XCTAssertEqual(paths.database.path, share.path + "/macvitals/macvitals.db")

        let runner = RecordingRunner()
        var oldJobs = Set(["healthcheck", "compact", "tempwatch", "bot", "update"].map { "com.mihaibojin.macvitals." + $0 })
        runner.respond = { call in
            let label = call.arguments.last?.split(separator: "/").last.map(String.init) ?? ""
            if call.arguments.first == "print" { return ProcessResult(status: oldJobs.contains(label) ? 0 : 1, output: "") }
            if call.arguments.first == "bootout" {
                XCTAssertNotNil(oldJobs.remove(label))
                XCTAssertTrue(fm.fileExists(atPath: share.path + "/macvitals/macvitals.db"), "Stop jobs before moving state")
            }
            return ProcessResult(status: 0, output: "")
        }
        var namespaces: [String] = []
        var installer = Installer(paths: paths, settings: try Settings.load(paths), runner: runner, dryRun: true, validatePlatform: {},
                                  checkCredentials: { paths, _ in namespaces.append(paths.secretNamespace) },
                                  sudoers: directory.appendingPathComponent("sudoers.d"))
        try installer.run()
        XCTAssertTrue(fm.fileExists(atPath: oldPlist.path))
        XCTAssertFalse(fm.fileExists(atPath: config.path + "/herdofmacs"))

        installer.dryRun = false
        installer.fromUpdate = true
        runner.calls = []
        XCTAssertThrowsError(try installer.run()) { XCTAssertTrue("\($0)".contains("in a terminal")) }
        installer.fromUpdate = false
        installer.checkCredentials = { _, _ in throw VitalsError("missing") }
        XCTAssertThrowsError(try installer.run()) { XCTAssertTrue("\($0)".contains("herdofmacs::TELEGRAM_TOKEN")) }
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertTrue(fm.fileExists(atPath: oldPlist.path))

        installer.checkCredentials = { paths, _ in namespaces.append(paths.secretNamespace) }
        installer.attended = false // Nobody can type a sudo password.
        try installer.run()
        XCTAssertEqual(Set(namespaces), ["herdofmacs"])
        XCTAssertTrue(oldJobs.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: oldPlist.path))
        XCTAssertTrue(fm.fileExists(atPath: agents.path + "/com.herdofmacs.bot.plist"))
        XCTAssertNil(try? fm.destinationOfSymbolicLink(atPath: bin.path + "/macvitals-bot"))
        XCTAssertTrue(runner.calls.contains { $0.arguments == ["-n", "/bin/rm", "-f", directory.path + "/sudoers.d/macvitals"] })
        for parent in [config, share] {
            XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: parent.path + "/macvitals"), "herdofmacs")
        }
        let moved = try Paths(environment: ["HOME": directory.path], repository: repository)
        XCTAssertEqual(moved.secretNamespace, "herdofmacs")
        XCTAssertEqual(moved.database.path, share.path + "/herdofmacs/herdofmacs.db")
        XCTAssertEqual(try Database(moved.database).query("SELECT status FROM update_runs").count, 1)
        XCTAssertEqual(readText(moved.data.appendingPathComponent("bot_offset")), "77")
        XCTAssertEqual(try Settings.load(moved).machine_name, "Custom Mac")
    }
    func testInstallerRepairsExcludedMarketplaceStepsExceptDuringDryRun() throws {
        let file = paths.config.appendingPathComponent("config.yaml")
        let original = "machine_name: Custom Mac\nupdate: {tools: [brew_formula]}\n"
        try atomicWrite(original, to: file)
        var installer = Installer(paths: paths, settings: try Settings.load(paths), runner: RecordingRunner(),
                                  dryRun: true, validatePlatform: {}, checkCredentials: { _, _ in })
        try installer.run()
        XCTAssertEqual(readText(file), original)
        installer.dryRun = false
        try installer.run()
        let settings = try Settings.load(paths)
        XCTAssertEqual(settings.update?.tools, ["brew_formula", "claude_code_plugins", "custom_commands"])
        XCTAssertEqual(settings.machine_name, "Custom Mac")
    }
}
