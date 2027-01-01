import Foundation

/// One command of `herd`: a verb and, for most, what it acts on. The help and the argument check read
/// this table. Telegram has the same names, joined with `_`, and leaves `get` out; see `BotCommand.all`.
struct Command {
    struct Option {
        let name: String
        /// What follows the flag, or empty for a switch.
        var value = ""
        var required = false
        var valueIsOptional = false
        var choices: [String] { Command.choices(value) }
        var usage: String {
            let text = value.isEmpty ? name : "\(name) \(valueIsOptional ? "[\(value)]" : value)"
            return required ? text : "[\(text)]"
        }
    }
    struct Arguments {
        /// A switch, and an optional value that was not given, hold an empty text.
        var options: [String: String] = [:]
        var operands: [String] = []
        subscript(option: String) -> String? { options[option] }
        func has(_ option: String) -> Bool { options[option] != nil }
    }
    let verb, noun: String
    let options: [Option]
    /// Optional ones are in brackets. `[arguments]` takes every word that is left.
    let operands: [String]
    /// The first sentence stands alone in `herd help`.
    let text: String
    /// Printed below the command in its own help, as it is.
    let details: String
    init(_ verb: String, _ noun: String = "", _ options: [Option] = [], operands: [String] = [], text: String, details: String = "") {
        self.verb = verb; self.noun = noun; self.options = options; self.operands = operands; self.text = text; self.details = details
    }

    private static let addMachine = """
          herd add machine --interactive   Asks for everything, step by step
          herd add machine user@host       Asks nothing; one of your SSH keys must
                                           already log in there

        It sets up:
          1. Login. One of this machine's SSH keys logs in as that user. Sessions use
             it. The key needs no passphrase, or is in the SSH agent.
          2. Rebooting. A new key in ~/.ssh, without a passphrase, that can only
             reboot that machine: no shell and no other command. Adds one sudo rule
             there, so sudo needs the password once.
          3. FileVault, if that Mac uses it. A reboot then continues to the login
             window and does not stop at the locked disk. It needs the account's
             password each time. You can type it, or store it on this machine,
             encrypted with your GPG key in a dotsecenv vault. herd list machines
             shows the vault and the name.

          --disallow-rebooting             Only 1: no reboot key and no sudo rule
          --filevault-password             Store the password for 3. Reads stdin, or
                                           asks for it in a terminal
          --filevault-password-ref [name]  Use a password that is in the vault
                                           already. Without a name, lists the names
          --dry-run                        Show what would change, here and there
        """
    private static let removeMachine = """
        It removes:
          There  This machine's reboot key, the login key if herd installed it, and the
                 sudo rule if no other machine uses it. Your own SSH key stays.
          Here   The saved machine, its reboot key and the stored password.

        If it cannot log in there, it asks whether that machine is offline (keeps
        everything) or was wiped (forgets it here).

          --force    Forget it here when it cannot log in, without asking
        """
    private static let dryRun = Option(name: "--dry-run"), noNotify = Option(name: "--no-notify")
    private static let machine = Option(name: "--machine", value: "host")
    static let all: [Command] = [
        Command("get", "status", text: "Show health now, what is wrong or unusual, and sign-ins"),
        Command("get", "vitals", text: "Show sensor readings, power use, network addresses and the version"),
        Command("get", "history", operands: ["[N]"], text: "Show the last N checks and how now compares (default 5, max 20)"),
        Command("get", "cpu", text: "Show CPU and load trends over 24 hours"),
        Command("get", "load", text: "Show load now and its trend over 24 hours"),
        Command("get", "memory", text: "Show memory and swap trends over 24 hours"),
        Command("get", "swap", text: "Show swap usage over 24 hours"),
        Command("get", "thermals", text: "Show every named temperature sensor, and 24-hour trends"),
        Command("get", "temps", text: "Print every temperature sensor as JSON"),
        Command("get", "update-log", text: "Show progress or result of the last update"),
        Command("get", "logs", [Option(name: "--level", value: LogLevel.allCases.map(\.rawValue).joined(separator: "|")), Option(name: "--since", value: "duration"), Option(name: "--pretty")], operands: ["[N]"],
                text: "Print the last N log lines, newest first (default 50). With --level, leaves out the less serious ones. With --since, prints all lines of the last hours or days, such as 6h or 2d, or the last N of them. With --pretty, prints text for people instead of JSON, in color if the terminal has it"),
        Command("check", "config", [Option(name: "--repair")],
                text: "Validate the settings, and that updates include the plugins of Claude Code and Codex. With --repair, backs up the settings and adds what is missing, or creates the settings file"),
        Command("check", "credentials", text: "Verify dotsecenv access without printing values"),
        Command("check", "permissions", text: "Check whether macOS lets herd update other apps"),
        Command("unlock", "credentials", text: "Unlock the GPG key that reads the Telegram secrets. Reads the same vault and keyring as the background jobs, from any folder, and lets GPG ask for the passphrase"),
        Command("restart", "bot", text: "Restart the Telegram bot, unless the GPG key is locked: it could not read its token then"),
        Command("run", "update", [dryRun, noNotify, Option(name: "--app")],
                text: "Run topgrade, track results and restart jobs. With --app alone, update only HerdOfMacs.app with Homebrew and restart it"),
        Command("run", "healthcheck", [noNotify], text: "Collect metrics, store a check, send alerts"),
        Command("run", "tempwatch", [noNotify], text: "Sample temperatures and advance alert state"),
        Command("run", "compact", text: "Summarize whole days older than a week"),
        Command("run", "bot", [Option(name: "--print-commands")], text: "Run the authorized Telegram command loop, or print its command menu"),
        Command("run", "command", operands: ["<name>", "[arguments]"], text: "Run a command as Telegram does, such as run_update"),
        Command("new", "session", [Option(name: "--agent", value: "claude|codex", required: true), Option(name: "--name", value: "name"), machine], operands: ["[directory]"],
                text: "Start an agent session to control from its mobile app. Asks which trusted folder if no directory is given. With --machine, starts it on that Mac over SSH and attaches to it"),
        Command("list", "sessions", [Option(name: "--all"), machine],
                text: "List running Claude and Codex sessions, here or on another Mac over SSH. With --all, lists them here and on every machine in herd list machines"),
        Command("list", "machines", text: "List the machines that this one can log in to or reboot, and where their passwords are stored. Opens no connection"),
        Command("list", "clients", text: "On the gateway: list the Macs in the Telegram chat and when each was last connected"),
        Command("list", "directories", text: "List the trusted folders Telegram can start a session in"),
        Command("list", "outdated", text: "List available updates without installing them"),
        Command("connect", "machine", operands: ["[user@]host"], text: "Open Screen Sharing to another Mac"),
        Command("connect", "session", [machine], operands: ["[name]"],
                text: "Open a running tmux session in this terminal. Asks which if no name is given, and first on which machine once herd knows another. With --machine, opens one on another Mac over SSH and reconnects after sleep or network loss"),
        Command("kill", "session", operands: ["[name]"], text: "End an agent session"),
        Command("add", "machine", [Option(name: "--interactive"), Option(name: "--disallow-rebooting"), Option(name: "--filevault-password"),
                                   Option(name: "--filevault-password-ref", value: "name", valueIsOptional: true), dryRun], operands: ["[user@host]"],
                text: "Let this machine log in to another one, and reboot it", details: addMachine),
        Command("reboot", "machine", [dryRun], operands: ["[host]"],
                text: "Restart a machine that you added. A Mac with FileVault continues to the login window. `herd reboot machine` without a host asks which"),
        Command("remove", "machine", [Option(name: "--force")], operands: ["[host]"],
                text: "Take this machine's access to another one away, there and here", details: removeMachine),
        Command("remove", "client", operands: ["[host]"], text: "On the gateway: remove a Mac from the Telegram chat, by its Tailscale name"),
        Command("install", "", [dryRun, Option(name: "--from-update")], text: "Install links, configuration and jobs"),
        Command("uninstall", "", [dryRun], text: "Remove the jobs and links; keep settings, secrets and history"),
        Command("completions", operands: ["bash|zsh|fish"], text: "Print a script that completes these commands in your shell"),
        Command("version", text: "Show the version"),
        Command("help", operands: ["[arguments]"], text: "Show this help, or the help of one command"),
    ]
    /// Linux has no monitoring, updates or bot, so help and completions leave out their commands there.
    static let linux: [Command] = {
        let names: Set = ["check config", "new session", "list sessions", "list machines", "connect session", "kill session",
                          "add machine", "reboot machine", "remove machine", "uninstall", "completions", "version", "help"]
        return all.filter { names.contains($0.name) }
    }()
    #if os(Linux)
    static let offered = linux
    #else
    static let offered = all
    #endif
    /// What a verb with several commands is for.
    static let summaries = ["get": "Print a report, a reading or the log", "check": "Test a part of the setup", "run": "Run a job in this terminal",
                            "list": "List what you have", "connect": "Open another Mac's screen, or a session"]
    private static let spellings = [["session", "sessions", "s"], ["machine", "machines", "m"], ["client", "clients", "c"], ["directories", "directory", "dir", "d"], ["outdated", "o"]]

    var name: String { noun.isEmpty ? verb : "\(verb) \(noun)" }
    /// `get status` is `/status`.
    var telegramName: String { Self.normalized((verb == "get" ? noun : name).replacingOccurrences(of: " ", with: "-")).replacingOccurrences(of: "-", with: "_") }
    var nounSpellings: [String] { Self.spellings.first { $0.contains(noun) } ?? [noun] }
    /// `herd reboot mini` is `herd reboot machine mini`.
    var nounIsOptional: Bool { ["add", "connect", "reboot"].contains(verb) && noun == "machine" }
    /// `a|b` lists every accepted value.
    static func choices(_ value: String) -> [String] { value.contains("|") ? value.components(separatedBy: "|") : [] }
    var summary: String { text.components(separatedBy: ". ")[0] }
    static func isRequired(_ operand: String) -> Bool { !(operand.hasPrefix("[") && operand.hasSuffix("]")) }
    private static func normalized(_ word: String) -> String { word.lowercased().replacingOccurrences(of: "_", with: "-") }

    /// Verbs until 0.13.0: what to type now, and the verb or command that explains it.
    private static let renamed = ["read": ("herd get", "get"), "print": ("herd completions", "completions"), "repair": ("herd check config --repair", "check config")]

    enum Match {
        case command(Command, rest: [String])
        /// A verb alone.
        case verb([Command])
        case unknown(String, suggestions: [Command])
    }
    /// Finds `list sessions`, also when it is spelled `list s`, `list-sessions` or, as in Telegram, `list_sessions`.
    /// Finds every command on every system, but suggests only the offered ones.
    static func match(_ words: [String], offered: [Command] = Command.offered) -> Match {
        func fit(_ commands: [Command]) -> [Command] { commands.filter { command in offered.contains { $0.name == command.name } } }
        // Keeps an empty first part, so that `--uninstall` is no verb.
        let parts = normalized(words.first ?? "").split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map(String.init), rest = Array(words.dropFirst())
        let commands = all.filter { $0.verb == parts.first }
        if let (now, name) = renamed[parts[0]] {
            let noun = parts.count == 2 ? parts[1] : rest.first.map(normalized), named = all.filter { $0.name == name || $0.name == "\(name) \(noun ?? "")" }
            return .unknown("This command is now \(name == "get" && !named.isEmpty ? "herd \(named[0].name)" : now)", suggestions: fit(named.isEmpty ? all.filter { $0.verb == name } : named))
        }
        guard let first = commands.first else { return .unknown("Unknown command: \(words.first ?? "")", suggestions: []) }
        if first.noun.isEmpty { return parts.count == 1 ? .command(first, rest: rest) : .unknown("Unknown command: \(words[0])", suggestions: [first]) }
        if parts.count == 1 && rest.isEmpty { return .verb(fit(commands)) }
        let noun = parts.count == 2 ? parts[1] : normalized(rest[0])
        if let command = commands.first(where: { $0.nounSpellings.contains(noun) }) { return .command(command, rest: parts.count == 2 ? rest : Array(rest.dropFirst())) }
        if parts.count == 1, let command = commands.first(where: \.nounIsOptional) { return .command(command, rest: rest) }
        return .unknown("herd \(first.verb) cannot take: \(noun)", suggestions: fit(commands))
    }

    func parse(_ words: [String]) throws -> Arguments {
        var found = Arguments(), rest = words[...]
        func fail(_ problem: String) -> UsageError { UsageError(problem: problem, commands: [self]) }
        let takesRest = operands.last == "[arguments]"
        while let word = rest.popFirst() {
            guard word.hasPrefix("-"), !takesRest || found.operands.isEmpty else { found.operands.append(word); continue }
            guard let option = options.first(where: { $0.name == word }) else { throw fail("Unknown option: \(word)") }
            guard !found.has(word) else { throw fail("\(word) is given twice") }
            var value = ""
            if !option.value.isEmpty, let next = rest.first, !next.hasPrefix("-") { value = next; rest.removeFirst() }
            guard !value.isEmpty || option.value.isEmpty || option.valueIsOptional else { throw fail("\(word) needs a value") }
            guard option.choices.isEmpty || option.choices.contains(value) else { throw fail("\(word) must be \(option.choices.joined(separator: " or "))") }
            found.options[word] = value
        }
        if let missing = options.first(where: { $0.required && !found.has($0.name) }) { throw fail("Missing \(missing.usage)") }
        let required = operands.filter(Self.isRequired)
        guard found.operands.count >= required.count else { throw fail("Missing \(required[found.operands.count])") }
        guard takesRest || found.operands.count <= operands.count else { throw fail("Unexpected argument: \(found.operands[operands.count])") }
        for (operand, value) in zip(operands, found.operands) where !Self.choices(operand).isEmpty && !Self.choices(operand).contains(value) {
            throw fail("\(noun.isEmpty ? verb : noun) must be \(Self.choices(operand).joined(separator: " or "))")
        }
        return found
    }
}

/// A command that is unknown or incomplete. The terminal shows the help of the commands that fit.
struct UsageError: Error, CustomStringConvertible {
    let problem: String, commands: [Command]
    var description: String { problem + "\n\n" + help { text, _ in text } }
    func help(_ paint: Application.Paint) -> String { commands.isEmpty ? "Run herd help for the list of commands." : Application.help(for: commands, paint) }
}

extension Application {
    typealias Paint = (_ text: String, _ code: Int) -> String
    private static let bold = 1, green = 32, yellow = 33, cyan = 36
    private static let column = 33, lineWidth = 80
    /// Options are yellow, other words take `color`, and brackets and pipes stay plain.
    private static func syntax(_ text: String, _ color: Int, _ paint: Paint) -> String {
        var result = "", rest = text[...]
        while let first = rest.first {
            let isWord = !"[]<>| ".contains(first)
            let part = rest.prefix { !"[]<>| ".contains($0) == isWord }
            result += isWord ? paint(String(part), part.hasPrefix("-") ? yellow : color) : String(part)
            rest = rest.dropFirst(part.count)
        }
        return result
    }
    /// Lines of at most `width` characters, each with whole items.
    private static func wrap(_ items: [String], _ width: Int) -> [[String]] {
        var lines: [[String]] = [[]]
        for item in items {
            if !lines[lines.count - 1].isEmpty, (lines[lines.count - 1] + [item]).joined(separator: " ").count > width { lines.append([]) }
            lines[lines.count - 1].append(item)
        }
        return lines
    }
    private static func row(_ name: String, _ arguments: [String], _ text: String, _ paint: Paint) -> String {
        let indent = String(repeating: " ", count: column), length = 2 + ([name] + arguments).joined(separator: " ").count
        let usage = wrap([name] + arguments, lineWidth - 6).enumerated().map { line, items in
            (line == 0 ? "  " : "      ") + items.enumerated().map { syntax($1, line == 0 && $0 == 0 ? cyan : green, paint) }.joined(separator: " ")
        }.joined(separator: "\n")
        let lines = text.components(separatedBy: "\n").flatMap { wrap($0.components(separatedBy: " "), lineWidth - column).map { $0.joined(separator: " ") } }
        return usage + (length > column - 2 ? "\n" + indent : String(repeating: " ", count: column - length)) + lines.joined(separator: "\n" + indent)
    }
    /// The verbs, with what each can act on.
    static func help(_ offered: [Command] = Command.offered, _ paint: Paint = { terminalColor($0, $1) }) -> String {
        var verbs: [String] = []
        for command in offered where !verbs.contains(command.verb) { verbs.append(command.verb) }
        let rows = verbs.map { verb -> String in
            let commands = offered.filter { $0.verb == verb }
            guard commands.count > 1 else { return row(commands[0].name, [], commands[0].summary, paint) }
            return row(verb, [], "\(Command.summaries[verb] ?? ""):\n" + commands.map(\.noun).joined(separator: ", "), paint)
        }
        let hasBot = offered.contains { $0.name == "run bot" }
        return """
        \(paint(version, bold))
        \(paint("Usage:", bold)) herd \(syntax("<command>", cyan, paint)) \(syntax("[options]", yellow, paint))

        \(rows.joined(separator: "\n"))

        A verb alone, such as `herd list`, explains its commands.\(hasBot ? " Telegram has the same\nnames with underscores, such as /list_sessions, and /status for get status." : "")

        \(paint("Configuration:", bold)) ~/.config/herdofmacs/config.yaml\(hasBot ? "; Telegram secrets in dotsecenv" : "")
        \(paint("Data:", bold))          ~/.local/share/herdofmacs\(hasBot ? "/herdofmacs.db" : "")
        \(paint("Overrides:", bold))     HERDOFMACS_DIR, HERDOFMACS_CONFIG_DIR, HERDOFMACS_DATA_DIR
        """ + (hasBot ? """

                       SKIP_TELEGRAM=1 prints notifications and stops ntfy pushes;
                       it does not disable bot polling.
        """ : "")
    }
    static func help(for commands: [Command], _ paint: Paint = { terminalColor($0, $1) }) -> String {
        let rows = commands.map { command -> String in
            let required = command.operands.filter(Command.isRequired), options = command.options.map(\.usage)
            let name = command.nounIsOptional ? "\(command.verb) [\(command.noun)]" : command.name
            return row(name, required + options + command.operands.filter { !Command.isRequired($0) }, command.text, paint)
        }
        let spellings = commands.filter { $0.nounSpellings.count > 1 }.map { command in
            "\(command.noun) can also be written \(command.nounSpellings.filter { $0 != command.noun }.joined(separator: " or "))."
        }
        let details = commands.count == 1 && !commands[0].details.isEmpty ? "\n\n" + commands[0].details : ""
        return "\(paint("Usage:", bold)) herd \(syntax("<command>", cyan, paint))\n\n" + rows.joined(separator: "\n") + details
            + (spellings.isEmpty ? "" : "\n\n" + spellings.joined(separator: "\n"))
    }
    public static func report(_ error: Error) {
        if JobLog.current == nil { FileHandle.standardError.write(Data(errorText(error).utf8)) } else { log("The job failed", error: error) }
    }
    static func errorText(_ error: Error) -> String {
        let paint: Paint = { terminalColor($0, $1, fd: STDERR_FILENO) }
        guard let usage = error as? UsageError else { return paint("herd: \(error)", 31) + "\n" }
        return paint("herd: \(usage.problem)", 31) + "\n\n" + usage.help(paint) + "\n"
    }
}
