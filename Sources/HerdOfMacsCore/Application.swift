import Foundation
import CProcess

public enum Application {
    /// The release in HerdOfMacs.app, `git describe` in a checkout.
    public static let version = "herd " + String(cString: mv_version())
    static let commands: [(name: String, arguments: String, text: String)] = [
        ("temps", "", "Read all Apple Silicon temperatures as JSON"),
        ("healthcheck", "[--no-notify]", "Collect metrics, store a check, send alerts"),
        ("compact", "", "Summarize whole days older than a week"),
        ("status | vitals | history", "[N]", "Read health reports"),
        ("load", "", "Show 1m, 5m and 60m load and 24-hour trends"),
        ("cpu | memory | swap | thermals", "", "Show hourly trends for the last 24 hours"),
        ("tempwatch", "[--no-notify]", "Sample temperatures and advance alert state"),
        ("update", "[--dry-run] [--no-notify]", "Run topgrade, track results and restart jobs"),
        ("update", "--app", "Upgrade only HerdOfMacs.app with Homebrew\nand restart it"),
        ("config check", "", "Validate settings and report excluded\nmarketplace steps"),
        ("config repair", "", "Back up settings and enable missing\nmarketplace steps"),
        ("bot", "[--print-commands]", "Run the authorized Telegram command loop"),
        ("credentials check", "", "Verify dotsecenv access without printing values"),
        ("permissions", "", "Check whether macOS lets herd update other apps"),
        ("reboot", "[--machine name] [--password-secret reference] [--dry-run]", "Reboot another Mac past FileVault once;\nasks which if not given"),
        ("reboot setup", "user@host [--password-secret [reference]] [--dry-run]", "Deploy a restricted restart key over normal\nSSH; asks for an optional password to store,\nor reads stdin"),
        ("connect", "[user@]host", "Open Screen Sharing to another Mac"),
        ("new-session", "--agent claude|codex [directory] [name] [--machine [user@]host]", "Start an agent session to control from its\nmobile app; asks which trusted folder if no\ndirectory is given. With --machine, start it\non that Mac over SSH and attach to it"),
        ("attach-session", "--machine [user@]host [name]", "Open a tmux session on another Mac over SSH\nand reconnect after sleep or network loss;\nasks which session if no name is given"),
        ("list-sessions", "[--machine [user@]host]", "List running Claude and Codex sessions,\nhere or on another Mac over SSH"),
        ("kill-session", "[name]", "End an agent session"),
        ("list-directories", "", "List the trusted folders Telegram can start\na session in"),
        ("list-machines", "", "On the gateway: list your Macs and when each\nwas last connected"),
        ("remove-machine", "[host]", "On the gateway: remove a Mac from the chat,\nby its Tailscale name"),
        ("outdated", "", "List available updates without installing them"),
        ("update-log", "", "Show progress or result of the last update"),
        ("command", "<name> [arguments]", "Run a command as Telegram does\n(e.g. command update)"),
        ("install", "[--dry-run] [--from-update]", "Install links, configuration and jobs"),
        ("uninstall", "[--dry-run]", "Remove the jobs and links;\nkeep settings, secrets and history"),
        ("version", "", "Show the version"),
        ("help", "", "Show this help"),
    ]
    typealias Paint = (_ text: String, _ code: Int) -> String
    static func help(_ paint: Paint = { terminalColor($0, $1) }) -> String {
        let bold = 1, green = 32, yellow = 33, cyan = 36, width = 29
        // Options are yellow, other words take `color`, and brackets and pipes stay plain.
        func syntax(_ text: String, _ color: Int) -> String {
            var result = "", rest = text[...]
            while let first = rest.first {
                let isWord = !"[]<>| ".contains(first)
                let part = rest.prefix { !"[]<>| ".contains($0) == isWord }
                result += isWord ? paint(String(part), part.hasPrefix("-") ? yellow : color) : String(part)
                rest = rest.dropFirst(part.count)
            }
            return result
        }
        let indent = String(repeating: " ", count: width + 4)
        let rows = commands.map { name, arguments, text in
            let length = name.count + (arguments.isEmpty ? 0 : 1 + arguments.count)
            let usage = "  " + syntax(name, cyan) + (arguments.isEmpty ? "" : " " + syntax(arguments, green))
            return usage + (length > width ? "\n" + indent : String(repeating: " ", count: width + 2 - length))
                + text.replacingOccurrences(of: "\n", with: "\n" + indent)
        }
        return """
        \(paint(version, bold))
        \(paint("Usage:", bold)) herd \(syntax("<command>", cyan)) \(syntax("[options]", yellow))

        \(rows.joined(separator: "\n"))

        Telegram uses these names with underscores, e.g. /list_sessions. It has one
        command per agent: /new_session_claude and /new_session_codex.

        \(paint("Configuration:", bold)) ~/.config/herdofmacs/config.yaml; Telegram secrets in dotsecenv
        \(paint("Data:", bold))          ~/.local/share/herdofmacs/herdofmacs.db
        \(paint("Overrides:", bold))     HERDOFMACS_DIR, HERDOFMACS_CONFIG_DIR, HERDOFMACS_DATA_DIR
                       SKIP_TELEGRAM=1 prints notifications and stops ntfy pushes;
                       it does not disable bot polling.
        """
    }
    public static func errorText(_ error: Error) -> String { terminalColor("herd: \(error)", 31, fd: STDERR_FILENO) + "\n" }
    static func skipsNotifications(_ args: [String], environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        args.contains("--no-notify") || environment["SKIP_TELEGRAM"] == "1"
    }
    /// Takes `--machine <host>` out of the arguments.
    static func machine(_ args: inout [String]) -> String? {
        guard let flag = args.firstIndex(of: "--machine"), flag + 1 < args.count else { return nil }
        defer { args.removeSubrange(flag...flag + 1) }
        return args[flag + 1]
    }
    static func newSession(_ args: [String]) throws -> (agent: String, directory: String?, name: String?) {
        let flag = args.firstIndex(of: "--agent") ?? args.endIndex
        let rest = Array(args[..<flag] + args.dropFirst(flag + 2))
        guard flag + 1 < args.count, Sessions.agents.contains(args[flag + 1]), rest.count <= 2, !rest.contains(where: { $0.hasPrefix("-") }) else {
            throw VitalsError("Usage: herd new-session --agent \(Sessions.agents.joined(separator: "|")) [directory] [name] [--machine [user@]host]")
        }
        return (args[flag + 1], rest.first, rest.dropFirst().first)
    }
    static func rebootOptions(_ args: [String]) throws -> [String: String] {
        var options: [String: String] = [:], rest = args[...]
        while let flag = rest.popFirst() {
            guard ["--machine", "--password-secret"].contains(flag), options[flag] == nil,
                  let value = rest.popFirst(), !value.hasPrefix("--") else {
                throw VitalsError("Usage: herd reboot [--machine name] [--password-secret reference] [--dry-run], or herd reboot setup user@host [--password-secret [reference]] [--dry-run]")
            }
            options[flag] = value
        }
        return options
    }
    public static func run(arguments: [String], executableName: String) async throws -> Int32 {
        mv_install_signal_handlers()
        var args = arguments
        let aliases = ["herd-healthcheck": "healthcheck", "herd-compact": "compact", "herd-tempwatch": "tempwatch", "herd-update": "update", "herd-bot": "bot", "apple-temps": "temps"]
        if let alias = aliases[executableName] { args.insert(alias, at: 0) }
        if args.isEmpty || ["help", "--help", "-h"].contains(args[0]) { print(help()); return 0 }
        if args.count == 2 && args.last == "--help" { print(help()); return 0 }
        if args == ["version"] || args == ["--version"] { print(version); return 0 }
        let name = ParsedCommand(args[0]).name
        if name == "new_session" { args[0] = "new-session" }
        // `herd update` does the work here; its bot command starts the update job.
        // `herd new-session` takes any directory; the bot's commands take trusted projects.
        let isBotCommand = BotCommand.all.contains { $0.name == name && name != "update" && !name.hasPrefix("new_session_") }
        let command = isBotCommand ? "command" : args.removeFirst()
        let allowed: [String: Set<String>] = ["temps": [], "compact": [], "healthcheck": ["--no-notify"], "tempwatch": ["--no-notify"],
            "update": ["--dry-run", "--no-notify", "--app"], "bot": ["--print-commands"], "credentials": ["check"],
            "install": ["--dry-run", "--from-update"], "uninstall": ["--dry-run"], "config": ["check", "repair"], "permissions": ["--probe"]]
        if !["command", "reboot", "connect", "new-session", "attach-session"].contains(command) {
            guard let flags = allowed[command], args.allSatisfy({ flags.contains($0) }) else { throw VitalsError("Unknown command or option. Run herd help.") }
        }
        if command == "bot" && args.contains("--print-commands") { print(BotCommand.all.map(\.menu).joined(separator: "\n")); return 0 }
        if command == "temps" {
            print(try TemperatureSample.read(everything: true).json()); return 0
        }
        if command == "permissions" && args == ["--probe"] { print(AppManagement.probe().rawValue); return 0 }
        let paths = try Paths()
        if command == "uninstall" {
            // A broken config.yaml must not block this, so it uses the default settings.
            try Installer(paths: paths, settings: Settings.parse("{}"), runner: ProcessRunner(), dryRun: args.contains("--dry-run")).uninstall(); return 0
        }
        if command == "permissions" {
            try platformCheck()
            let result = try AppManagement(paths: paths, runner: ProcessRunner()).request()
            print(result.message)
            return result.access == .denied ? 1 : 0
        }
        if command == "compact" {
            let lock = try JobLock(paths.data.appendingPathComponent("compact.lock"))
            defer { withExtendedLifetime(lock) {} }
            try Database(paths.database).compact()
            return 0
        }
        if command == "config" {
            guard args == ["check"] || args == ["repair"] else { throw VitalsError("Usage: herd config check|repair") }
            let file = paths.config.appendingPathComponent("config.yaml")
            // First, so that errors show it too.
            print("Configuration file: \(file.path)")
            if args == ["repair"] { print(try Installer.repairConfiguration(paths)); return 0 }
            guard FileManager.default.fileExists(atPath: file.path) else {
                throw VitalsError("Configuration not found: \(file.path). Run herd config repair to create it.")
            }
            if let warning = try Settings.load(paths).marketplaceWarning { throw VitalsError(warning) }
            print("Configuration is valid and permits marketplace updates.")
            return 0
        }
        if name == "list_sessions", args.contains("--machine") {
            guard let host = machine(&args), args.count == 1 else { throw VitalsError("Usage: herd list-sessions [--machine [user@]host]") }
            print(try RemoteSessions(runner: ProcessRunner()).list(host: host)); return 0
        }
        // Another machine's sessions follow its settings, not this Mac's.
        if command == "attach-session" || (command == "new-session" && args.contains("--machine")) {
            let host = machine(&args), remote = RemoteSessions(runner: ProcessRunner())
            if command == "new-session" {
                let request = try newSession(args)
                guard let host else { throw VitalsError("Usage: herd new-session --agent \(Sessions.agents.joined(separator: "|")) [directory] [name] [--machine [user@]host]") }
                return try remote.attach(host: host, name: remote.start(host: host, agent: request.agent, directory: request.directory, name: request.name))
            }
            guard let host, args.count <= 1, !args.contains(where: { $0.hasPrefix("-") }) else { throw VitalsError("Usage: herd attach-session --machine [user@]host [name]") }
            return try remote.attach(host: host, name: args.first)
        }
        let settings = try Settings.load(paths)
        if command == "connect" {
            guard args.count == 1 else { throw VitalsError("Usage: herd connect [user@]host") }
            try platformCheck()
            let url = try AuthRestart(paths: paths, settings: settings).screenSharingURL(args[0])
            _ = try ProcessRunner().output("open", [url])
            print("Opening \(url)"); return 0
        }
        if command == "reboot" {
            let dryRun = args.last == "--dry-run"
            if dryRun { args.removeLast() }
            let runner = ProcessRunner()
            if args.first == "setup", args.count == 2 || ((3...4).contains(args.count) && args[2] == "--password-secret") {
                print(try AuthRestartSetup(paths: paths, settings: settings, runner: runner).run(
                    destination: args[1], passwordSecret: args.count == 4 ? args[3] : nil,
                    useHostSecret: args.count == 3, dryRun: dryRun))
            } else {
                let options = try rebootOptions(args)
                print(try AuthRestart(paths: paths, settings: settings).run(
                    host: options["--machine"], passwordSecret: options["--password-secret"], dryRun: dryRun))
            }
            return 0
        }
        let runner = ProcessRunner()
        if command == "new-session" {
            let request = try newSession(args)
            try platformCheck()
            let sessions = Sessions(paths: paths, settings: settings, runner: runner)
            try sessions.requireRemoteControl()
            let directory = try sessions.directory(request.directory ?? sessions.chooseDirectory(request.agent))
            print(try await sessions.start(agent: request.agent, directory: directory, label: sessions.abbreviated(directory.path),
                                           requestedName: request.name, attended: true, ack: { log($0) }).plain)
            return 0
        }
        if command == "credentials" {
            guard args == ["check"] else { throw VitalsError("Usage: herd credentials check") }
            _ = try Credentials.load(paths, settings: settings)
            print("Telegram credentials are available through dotsecenv (no pinentry).")
            return 0
        }
        if command == "install" {
            try Installer(paths: paths, settings: settings, runner: runner, dryRun: args.contains("--dry-run"), fromUpdate: args.contains("--from-update")).run(); return 0
        }
        if command == "command" {
            guard !args.isEmpty else { throw VitalsError("Specify a bot command; run herd command help") }
            let parsed = ParsedCommand(args.joined(separator: " "))
            if !["help", "history", "cpu", "load", "memory", "swap", "thermals", "update_log", "list_directories", "list_sessions", "list_machines", "remove_machine"].contains(parsed.name) { try platformCheck() }
            let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: runner)
            print(try await dispatcher.reply(parsed, ack: { log($0) }).plain); return 0
        }
        try platformCheck()
        if command == "bot" {
            guard ProcessInfo.processInfo.environment["SKIP_TELEGRAM"] != "1" else { throw VitalsError("Unset SKIP_TELEGRAM to run the live bot; --print-commands is offline") }
            guard settings.telegramEnabled else { throw VitalsError("Telegram is off: config.yaml sets telegram.enabled to false") }
            signal(SIGHUP, mv_request_reload)
            guard settings.runsBot else { throw VitalsError("config.yaml sets telegram.role to notifier, so this Mac only sends alerts") }
            let telegram = try Telegram(Credentials.load(paths, settings: settings))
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
                let watch = TailnetWatch(tailnet: tailnet, machine: settings.machineName, file: paths.data.appendingPathComponent("tailnet_outage"), send: send)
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
            }, route: route, home: home) { command, messenger in
                // The bot is long-lived; changes to session/update settings
                // should apply to the next command without restarting it.
                let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.load(paths), runner: runner)
                return try await dispatcher.reply(command, ack: messenger.send)
            }
            try await bot.run(); return 0
        }
        let telegramWorks = { _ = try await Telegram(Credentials.load(paths, settings: settings)).request("getMe", fields: [:], timeout: 10) }
        if command == "update" && args.contains("--app") {
            guard args == ["--app"] else { throw VitalsError("Usage: herd update --app") }
            // A locked vault must not block the button, so the report then goes only to the log.
            let messenger: Messaging = skipsNotifications(args) ? ConsoleMessenger()
                : (try? Telegram.notifier(paths, settings: settings)) ?? ConsoleMessenger(tag: "Telegram is unavailable")
            print(try await Updater(paths: paths, settings: settings, runner: runner, messenger: messenger, desktopApps: DesktopApp.running,
                                    telegramWorks: telegramWorks).upgradeApp())
            return 0
        }
        let skip = skipsNotifications(args)
        if command == "healthcheck" {
            var collector = HealthCollector(runner: runner, settings: settings, home: paths.home)
            if !skip && settings.telegramEnabled { collector.telegramProblem = { Credentials.problem(paths, settings: settings) } }
            let report = try await HealthCheck(paths: paths, collector: collector).run(notify: !skip)
            print(report.text); return 0
        }
        let messenger: Messaging = skip ? ConsoleMessenger() : try Telegram.notifier(paths, settings: settings)
        switch command {
        case "tempwatch":
            print(try await TemperatureWatcher(paths: paths, settings: settings, messenger: messenger).run(sample: TemperatureSample.read())); return 0
        case "update":
            let updater = Updater(paths: paths, settings: settings, runner: runner, messenger: messenger, desktopApps: DesktopApp.running, telegramWorks: telegramWorks)
            return try await updater.run(dryRun: args.contains("--dry-run"))
        default: throw VitalsError("Unknown command")
        }
    }
}
