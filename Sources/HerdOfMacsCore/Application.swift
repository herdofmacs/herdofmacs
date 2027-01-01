import Foundation
import CProcess

public enum Application {
    /// The release in HerdOfMacs.app, `git describe` in a checkout.
    static let release = String(cString: mv_version())
    public static let version = "herd " + release
    static func skipsNotifications(_ args: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        args.contains("--no-notify") || environment["SKIP_TELEGRAM"] == "1"
    }
    static func botNote(_ paths: Paths, _ runner: Running, installed: String = version) -> String? {
        paths.botVersion(runner).map { bot in
            "herd \(bot)" == installed ? "The bot runs this version too." : "The bot still runs \(bot). To restart it on this version, run: herd install"
        }
    }
    public static func run(arguments: [String], executableName: String) async throws -> Int32 {
        mv_install_signal_handlers()
        var args = arguments
        if executableName == "apple-temps" { args = ["get", "temps"] + args }
        if let job = Installer.jobs.first(where: { "herd-" + $0 == executableName }) { args = ["run", job] + args }
        if args == ["check", "permissions", "--probe"] { print(AppManagement.probe().rawValue); return 0 }
        if args == ["--version"] { args = ["version"] }
        if args.isEmpty || ["help", "--help", "-h"].contains(args[0]) { args = Array(args.dropFirst()) + ["--help"] }
        let wantsHelp = ["--help", "-h"].contains(args[args.count - 1])
        if wantsHelp { args.removeLast() }
        if args.isEmpty { print(help()); return 0 }
        let command: String, telegramName: String, given: Command.Arguments
        switch Command.match(args) {
        case .verb(let commands):
            if commands.isEmpty { try platformCheck() }
            print(help(for: commands)); return 0
        case .unknown(let problem, let suggestions): throw UsageError(problem: problem, commands: suggestions)
        case .command(let found, let rest):
            // Its help would explain a command that cannot run here.
            if !Command.offered.contains(where: { $0.name == found.name }), wantsHelp || (try? found.parse(rest)) == nil { try platformCheck() }
            if wantsHelp { print(help(for: [found])); return 0 }
            command = found.name; telegramName = found.telegramName; args = rest; given = try found.parse(rest)
        }
        if command == "version" {
            print(version)
            // Only for a person: the updater compares the output with the version.
            if isatty(STDOUT_FILENO) != 0, let paths = try? Paths(), let note = botNote(paths, ProcessRunner()) { print(note) }
            return 0
        }
        if command == "completions" { print(try Completions.script(given.operands[0]), terminator: ""); return 0 }
        if command == "run bot" && given.has("--print-commands") { print(BotCommand.all.map(\.menu).joined(separator: "\n")); return 0 }
        if command == "get temps" {
            print(try TemperatureSample.read(everything: true).json()); return 0
        }
        if command == "get logs" {
            func fail(_ problem: String) -> UsageError { UsageError(problem: problem, commands: Command.all.filter { $0.name == command }) }
            var since: Date?
            if let text = given["--since"] {
                guard let duration = Settings.duration(text) else { throw fail("--since must be 1 to 999 hours or days, such as 6h or 2d") }
                since = Date().addingTimeInterval(-duration)
            }
            guard let limit = Int(given.operands.first ?? (since == nil ? "50" : "\(Int.max)")), limit > 0 else { throw fail("N must be a whole number above 0") }
            let lines = try LogReader().lines(level: given["--level"].flatMap(LogLevel.init), since: since, limit: limit, pretty: given.has("--pretty"))
            if lines.isEmpty { log("No log lines\(given["--level"].map { " of level \($0) or worse" } ?? "")\(given["--since"].map { " from the last \($0)" } ?? "") in \(JobLog.file)") } else { print(lines.joined(separator: "\n")) }
            return 0
        }
        let paths = try Paths()
        if command == "uninstall" {
            // A broken config.yaml must not block this, so it uses the default settings.
            try Installer(paths: paths, settings: Settings.parse("{}"), runner: ProcessRunner(), dryRun: given.has("--dry-run")).uninstall(); return 0
        }
        if command == "check permissions" {
            try platformCheck()
            let result = try AppManagement(paths: paths, runner: ProcessRunner()).request()
            print(result.message)
            return result.access == .denied ? 1 : 0
        }
        if command == "run compact" {
            let lock = try JobLock(paths.data.appendingPathComponent("compact.lock"))
            defer { withExtendedLifetime(lock) {} }
            try Database(paths.database).compact()
            log("Compacted the database")
            return 0
        }
        if command == "check config" {
            let file = paths.config.appendingPathComponent("config.yaml")
            // First, so that errors show it too.
            print("Configuration file: \(file.path)")
            if given.has("--repair") { print(try Installer.repairConfiguration(paths)); return 0 }
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw VitalsError("Configuration not found: \(file.path). Run herd check config --repair to create it.")
            }
            if let warning = try Settings.load(paths).marketplaceWarning { throw VitalsError(warning) }
            print("Configuration is valid and permits marketplace updates.")
            return 0
        }
        // Another machine's sessions follow its settings, not this Mac's.
        var remote = RemoteSessions(runner: ProcessRunner())
        remote.hostsFile = paths.data.appendingPathComponent("session_hosts")
        if command == "list machines" {
            print(try SavedMachines(restart: AuthRestart(paths: paths, settings: Settings.load(paths)), answered: remote.answered).list()); return 0
        }
        if command.hasSuffix(" session") || command.hasSuffix(" sessions") {
            // A broken settings file here must not stop another machine's sessions.
            remote.added = ((try? AuthRestart(paths: paths, settings: Settings.load(paths)).targets()) ?? []).map { "\($0.user)@\($0.host)" }
        }
        if given.has("--all") && given.has("--machine") { throw VitalsError("Use --all or --machine, not both") }
        if command == "connect session" { return try remote.attach(host: given["--machine"], name: given.operands.first) }
        if let host = given["--machine"] {
            if command == "list sessions" { print(try remote.list(host: host)); return 0 }
            let session = try remote.start(host: host, agent: given["--agent"]!, directory: given.operands.first, name: given["--name"])
            return try remote.attach(host: host, name: session)
        }
        let settings = try Settings.load(paths)
        if command == "connect machine" {
            try platformCheck()
            let url = try AuthRestart(paths: paths, settings: settings).screenSharingURL(given.operands[0])
            _ = try ProcessRunner().output("open", [url])
            print("Opening \(url)"); return 0
        }
        let runner = ProcessRunner()
        if given.has("--all") {
            print(remote.listAll(here: Sessions(paths: paths, settings: settings, runner: runner).list().plain)); return 0
        }
        if command == "add machine" {
            func fail(_ problem: String) -> UsageError { UsageError(problem: problem, commands: Command.all.filter { $0.name == command }) }
            var setup = AuthRestartSetup(paths: paths, settings: settings, runner: runner)
            setup.remember = remote.remember
            if given.has("--interactive") {
                guard given.options.count == 1, given.operands.isEmpty else { throw fail("--interactive asks for everything, so it takes no other argument") }
                if let refusal = promptRefusal() { throw fail("\(refusal). Use herd add machine user@host") }
                print(try setup.guide()); return 0
            }
            guard !given.has("--filevault-password") || !given.has("--filevault-password-ref") else { throw fail("Use --filevault-password or --filevault-password-ref, not both") }
            guard !given.has("--disallow-rebooting") || !(given.has("--filevault-password") || given.has("--filevault-password-ref")) else { throw fail("The FileVault password is for rebooting, which --disallow-rebooting leaves out") }
            if given["--filevault-password-ref"] == "" {
                let restart = AuthRestart(paths: paths, settings: settings), names = try restart.secretNames().sorted()
                print(names.isEmpty ? "\(restart.vaultName) has no secrets yet. Store one with --filevault-password." : "Names in \(restart.vaultName):\n" + names.map { "  " + $0 }.joined(separator: "\n")
                    + "\n\nNothing was changed. Pass one: herd add machine user@host --filevault-password-ref <name>")
                return 0
            }
            guard let destination = given.operands.first else {
                guard given.options.isEmpty else { throw fail("Missing user@host") }
                print(help(for: Command.all.filter { $0.name == command })); return 0
            }
            print(try setup.run(destination: destination, options: .init(allowsRebooting: !given.has("--disallow-rebooting"), readsPassword: given.has("--filevault-password"),
                                                                         reference: given["--filevault-password-ref"], dryRun: given.has("--dry-run"))))
            return 0
        }
        if command == "remove machine" {
            var removal = MachineRemoval(paths: paths, settings: settings, runner: runner)
            removal.answered = remote.answered; removal.forget = remote.forget
            print(try removal.run(host: given.operands.first, force: given.has("--force"))); return 0
        }
        if command == "reboot machine" {
            print(try AuthRestart(paths: paths, settings: settings).run(host: given.operands.first, dryRun: given.has("--dry-run")))
            return 0
        }
        if command == "new session" {
            let agent = given["--agent"]!
            #if !os(macOS)
            // shortcut: herd talks to Codex's app-server with macOS's Network framework only; port that to start Codex here.
            guard agent != "codex" else { throw VitalsError("On Linux, herd starts only Claude. Start Codex on a Mac: herd new session --machine <host> --agent codex") }
            #endif
            let sessions = Sessions(paths: paths, settings: settings, runner: runner)
            try sessions.requireRemoteControl()
            let directory = try sessions.directory(given.operands.first ?? sessions.chooseDirectory(agent))
            print(try await sessions.start(agent: agent, directory: directory, label: sessions.abbreviated(directory.path),
                                           requestedName: given["--name"], attended: true, ack: { log($0) }).plain)
            return 0
        }
        if command == "restart bot" {
            print(try restartBot(settings, runner) { _ = try Credentials.load(paths, settings: settings) })
            return 0
        }
        if command == "check credentials" || command == "unlock credentials" {
            if command == "unlock credentials" {
                if let refusal = promptRefusal() { throw VitalsError("\(refusal), and GPG must ask for the passphrase. Run herd unlock credentials in a terminal on this machine.") }
                print(terminalColor("Unlocking the GPG key for the Telegram secrets", 36) + "\n" + Credentials.sources(paths, settings: settings))
                try Credentials.unlock(paths, settings: settings)
            }
            _ = try Credentials.load(paths, settings: settings)
            print(terminalColor("Telegram credentials are available through dotsecenv (no pinentry).", 32))
            return 0
        }
        if command == "install" {
            try Installer(paths: paths, settings: settings, runner: runner, dryRun: given.has("--dry-run"), fromUpdate: given.has("--from-update")).run(); return 0
        }
        let asTelegram = command == "run command" ? ParsedCommand(given.operands.joined(separator: " ")) : ParsedCommand(command: telegramName, args)
        if command == "run command" || asTelegram.isSameInTerminal {
            if !["help", "history", "cpu", "load", "memory", "swap", "thermals", "update_log",
                 "list_directories", "list_sessions", "kill_session", "list_clients", "remove_client"].contains(asTelegram.name) { try platformCheck() }
            let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: runner)
            print(try await dispatcher.reply(asTelegram, ack: { log($0) }).plain); return 0
        }
        try platformCheck()
        if command == "run bot" {
            guard ProcessInfo.processInfo.environment["SKIP_TELEGRAM"] != "1" else { throw VitalsError("Unset SKIP_TELEGRAM to run the live bot; --print-commands is offline") }
            guard settings.telegramEnabled else { throw VitalsError("Telegram is off: config.yaml sets telegram.enabled to false") }
            signal(SIGHUP, mv_request_reload)
            guard settings.runsBot else { throw VitalsError("config.yaml sets telegram.role to notifier, so this Mac only sends alerts") }
            func tellGateway() async {
                #if os(macOS)
                let tailnet = Tailnet(runner: runner)
                guard settings.telegramRole == .client, tailnet.fullyAwake() else { return }
                do { try await LockedPing.send(to: tailnet.status().macs, outbox: Outbox(paths: paths)) }
                catch { log("Could not tell the gateway that the GPG key is locked", error: error) }
                #endif
            }
            guard let credentials = try await Credentials.whenUnlocked(waiting: tellGateway, { try Credentials.load(paths, settings: settings) }) else { return 0 }
            let telegram = Telegram(credentials)
            mv_watch_shutdown()
            let power = PowerEvents(machineName: settings.machineName, stateFile: paths.data.appendingPathComponent("last_boot"),
                                    telegramEnabled: { (try? Settings.load(paths).telegramEnabled) ?? true })
            var transport: BotTransport = telegram
            // Replaced when the token is.
            var active = telegram
            var offsetFile = paths.data.appendingPathComponent("bot_offset")
            var reloaded: (Telegram) -> BotTransport = { $0 }
            var route: ((String, Int64?, Int64, Date) throws -> Routing)?
            var home: (BotTransport) -> BotTransport = { $0 }
            var tasks: [Task<Void, Never>] = []
            #if os(macOS)
            let tailnet = Tailnet(runner: runner)
            func watch(_ send: @escaping (BotReply) async throws -> Void) {
                let watch = TailnetWatch(tailnet: tailnet, machine: settings.machineName, file: paths.data.appendingPathComponent("tailnet_outage"),
                                         autoRestart: { (try? Settings.load(paths).tailscaleAutoRestart) ?? false }, send: send)
                tasks.append(Task { while !Task.isCancelled { await watch.tick(); try? await Task.sleep(nanoseconds: 60_000_000_000) } })
            }
            if settings.telegramRole == .gateway {
                guard !telegram.chatID.hasPrefix("-") else { throw VitalsError("telegram.role: gateway needs a private chat with the bot; TELEGRAM_CHAT_ID is a group") }
                let machines = Machines(try Database(paths.database))
                let topic = TopicFile(paths)
                telegram.topicLost = { lost in
                    try? machines.forget(topic: lost)
                    if topic.current == lost { topic.lose(lost) }
                }
                let server = LinkServer(machines: machines, tailnet: tailnet, telegram: telegram)
                server.own = (settings.machineName, topic)
                route = { try machines.route($0, topic: $1, own: topic.current, name: settings.machineName, update: $2, received: $3) }
                home = { chat in topic.current.map(chat.inTopic) ?? chat }
                reloaded = { $0.topicLost = telegram.topicLost; server.use($0); active = $0; return $0 }
                tasks.append(Task { await server.run() })
                watch { [home] in try await home(active).send($0) }
            } else if settings.telegramRole == .client {
                let topic = TopicFile(paths)
                topic.attach(to: telegram, machine: settings.machineName)
                power.bootOnly = true
                offsetFile = paths.data.appendingPathComponent("link_offset")
                let last = (Int64(readText(offsetFile).trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1) - 1
                let client = LinkClient(machine: settings.machineName, token: telegram.credentials.token, tailnet: tailnet, topic: topic,
                                        problemFile: paths.data.appendingPathComponent("link_problem"), last: last)
                client.report = { try await active.send($0) }
                transport = LinkedTransport(telegram: telegram, client: client)
                reloaded = { topic.attach(to: $0, machine: settings.machineName); client.use(token: $0.credentials.token); active = $0; return LinkedTransport(telegram: $0, client: client) }
                tasks.append(Task { await client.run() })
                watch { try await active.send($0) }
            }
            #endif
            defer { tasks.forEach { $0.cancel() } }
            let bot = try BotLoop(transport: transport, offsetFile: offsetFile, power: power,
                                  reload: { [session = telegram.session, botID = telegram.credentials.botID, reloaded] in
                reloaded(try await Telegram.reloaded(paths, botID: botID, session: session))
            }, route: route, home: home, outbox: Outbox(paths: paths)) { command, messenger in
                // The bot is long-lived; changes to session/update settings
                // should apply to the next command without restarting it.
                let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.load(paths), runner: runner)
                return try await dispatcher.reply(command, ack: messenger.send)
            }
            try await bot.run(); return 0
        }
        let telegramProblem = { settings.telegramEnabled ? Credentials.problem(paths, settings: settings) : nil }
        let telegramWorks = { _ = try await Telegram(Credentials.load(paths, settings: settings)).request("getMe", fields: [:], timeout: 10) }
        if given.has("--app") {
            guard given.options.count == 1 else { throw VitalsError("Use herd run update --app without other options") }
            // The updater refuses while the vault is locked and says how to unlock it, so this must not fail first.
            let messenger: Messaging = skipsNotifications(args) ? ConsoleMessenger()
                : (try? Telegram.notifier(paths, settings: settings)) ?? ConsoleMessenger(tag: "Telegram is unavailable")
            do {
                let result = try await Updater(paths: paths, settings: settings, runner: runner, messenger: messenger, desktopApps: DesktopApp.running,
                                               telegramWorks: telegramWorks, telegramProblem: telegramProblem).updateApp()
                logResult(result, terminal: result)
            } catch let refusal as Updater.Refusal { log("\(refusal)", level: .WARN); return Monitor.updateRefused }
            return 0
        }
        let skip = skipsNotifications(args)
        if command == "run healthcheck" {
            if JobLog.current != nil, let interval = settings.logInterval, let keep = settings.logKeep {
                // The window shows what its update adds to the log, so the move waits for an update.
                do { try LogRotation.standard?.rotate(every: interval, keep: keep, busy: { Updater.running(paths) }) }
                catch { log("Could not rotate the log", error: error) }
            }
            var collector = HealthCollector(runner: runner, settings: settings, home: paths.home)
            if !skip { collector.telegramProblem = telegramProblem }
            let report = try await HealthCheck(paths: paths, collector: collector).run(notify: !skip)
            // Without a bot, nothing else sends what was saved while the key was locked.
            if !skip, !settings.runsBot, let telegram = try? Telegram.notifier(paths, settings: settings), !(telegram is OutboxMessenger) {
                do { try await Outbox(paths: paths).flush { try await telegram.send($0) } } catch { log("Cannot send the saved messages", error: error) }
            }
            // The database holds the readings.
            logResult("Health check", level: report.logLevel, ["status": report.status, "issues": report.issues], terminal: report.text)
            return 0
        }
        let messenger: Messaging = skip ? ConsoleMessenger() : try Telegram.notifier(paths, settings: settings)
        switch command {
        case "run tempwatch":
            let sample = try TemperatureSample.read()
            let state = try await TemperatureWatcher(paths: paths, settings: settings, messenger: messenger).run(sample: sample)
            logResult("Temperature check", level: state.alerted ? .WARN : .INFO,
                      ["avg_c": decimal(sample.cpu_die_avg), "max_c": decimal(sample.cpu_die_max), "streak": state.streak, "alerted": state.alerted],
                      terminal: "avg=\(number(sample.cpu_die_avg))°C max=\(number(sample.cpu_die_max))°C streak=\(state.streak) alerted=\(state.alerted)")
            return 0
        case "run update":
            let updater = Updater(paths: paths, settings: settings, runner: runner, messenger: messenger, desktopApps: DesktopApp.running, telegramWorks: telegramWorks)
            return try await updater.run(dryRun: given.has("--dry-run"))
        default: throw VitalsError("Unknown command")
        }
    }
}

extension Application {
    /// The running bot keeps its token in memory, so it must not stop before a new one can read it.
    static func restartBot(_ settings: Settings, _ runner: Running, readSecrets: () throws -> Void) throws -> String {
        guard settings.runsBot else { throw VitalsError("This Mac runs no bot: config.yaml turns Telegram off or sets telegram.role to notifier.") }
        do { try readSecrets() } catch { throw VitalsError("The bot was not restarted. \(error)") }
        let job = "gui/\(getuid())/\(Paths.label).bot"
        do { _ = try runner.output("launchctl", ["print", job]) } catch { throw VitalsError("The bot's job is not installed. To install and start it, run herd install on this Mac.") }
        do { _ = try runner.output("launchctl", ["kickstart", "-k", job]) } catch { throw VitalsError("The bot did not restart: \(error)\nTo install the job again, run herd install on this Mac.") }
        return terminalColor("The bot restarts", 32) + ". Its messages are in herd get logs --pretty."
    }
}
