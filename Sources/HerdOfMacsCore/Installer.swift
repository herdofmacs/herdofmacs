import Foundation
import Yams

struct Installer {
    var paths: Paths
    let settings: Settings
    let runner: Running
    var dryRun = false
    var fromUpdate = false
    var validatePlatform: () throws -> Void = platformCheck
    var checkCredentials: (Paths, Settings) throws -> Void = { paths, settings in
        _ = try Credentials.load(paths, settings: settings)
    }
    var sudoers = URL(fileURLWithPath: "/etc/sudoers.d")
    var attended = promptRefusal() == nil
    var homebrewBin = URL(fileURLWithPath: "/opt/homebrew/bin")
    static let jobs = ["healthcheck", "compact", "tempwatch", "bot", "update"]
    var jobs: [String] { Self.jobs }
    var domain: String { "gui/\(getuid())" }
    func action(_ description: String, _ body: () throws -> Void) throws {
        print("\(dryRun ? "[dry-run] " : "")\(description)")
        if !dryRun { try body() }
    }
    func run() throws {
        if !dryRun { try validatePlatform() }
        // Fail before changing running jobs or installing anything. Vault/key
        // setup remains an explicit user operation, never an installer side effect.
        let fm = FileManager.default
        let agents = paths.home.appendingPathComponent("Library/LaunchAgents")
        let legacyLabels = jobs.map { "com.mihaibojin.macvitals." + $0 }
        let renaming = hasLegacyState || legacyLabels.contains { fm.fileExists(atPath: agents.appendingPathComponent($0 + ".plist").path) }
        if renaming && !dryRun {
            // The rename stops the update job and may need a sudo password.
            guard !fromUpdate else { throw VitalsError("Run herd install in a terminal once to finish the rename from macvitals to herdofmacs") }
            guard !Updater.running(paths) else { throw VitalsError("An update is running; run herd install again when it finishes") }
        }
        if settings.telegramEnabled {
            try action("Verify Telegram credentials through dotsecenv (no pinentry)") {
                var renamed = paths
                renamed.secretNamespace = "herdofmacs"
                do { try checkCredentials(renamed, settings) }
                catch {
                    let config = paths.config.appendingPathComponent("config.yaml").path
                    throw VitalsError("\(error)"
                        + (renaming ? "\nThe default secret names changed to herdofmacs::TELEGRAM_TOKEN and herdofmacs::TELEGRAM_CHAT_ID." : "")
                        + "\nTo run without Telegram, set telegram.enabled to false in \(config)"
                        + (fm.fileExists(atPath: config) ? "" : " (herd check config --repair creates it)")
                        + ".\nNothing was changed. Run herd install again after either fix.")
                }
            }
        }
        let localBin = paths.home.appendingPathComponent(".local/bin")
        let topgradeExists = (try? runner.output("topgrade", ["--version"])) != nil
        if !topgradeExists { try action("Install topgrade with Homebrew") { _ = try runner.output("brew", ["install", "topgrade"], timeout: 600) } }
        // Stop old dotfiles jobs before moving their state.
        for label in ["com.healthcheck.macmini", "com.healthcheck.bot", "com.tempwatch.macmini"] + legacyLabels {
            if (try? runner.output("launchctl", ["print", "\(domain)/\(label)"])) != nil {
                try action("Stop legacy job \(label)") { _ = try runner.output("launchctl", ["bootout", "\(domain)/\(label)"]) }
            }
            let file = agents.appendingPathComponent(label + ".plist")
            if fm.fileExists(atPath: file.path) { try action("Remove legacy plist \(file.path)") { try fm.removeItem(at: file) } }
        }
        for name in ["mac_healthcheck.sh", "mac_healthcheck_bot.sh", "mac_tempwatch.sh"] + jobs.map({ "macvitals-" + $0 }) {
            let link = localBin.appendingPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil {
                try action("Remove legacy link \(name)") { try fm.removeItem(at: link) }
            }
        }
        if hasLegacyState {
            let moved = try moveLegacyState()
            if !dryRun { return try moved.run() }
        }
        for directory in [paths.config, paths.data, agents, localBin] {
            try action("Ensure \(directory.path)") { try fm.createDirectory(at: directory, withIntermediateDirectories: true) }
        }
        let legacyData = paths.home.appendingPathComponent(".local/share/mac_healthcheck")
        for file in (try? fm.contentsOfDirectory(at: legacyData, includingPropertiesForKeys: nil)) ?? [] {
            let name = file.lastPathComponent
            guard name.hasPrefix("healthcheck.db") || ["bot_offset", "last_notification", "tempwatch_state"].contains(name) else { continue }
            let destination = paths.data.appendingPathComponent(name.replacingOccurrences(of: "healthcheck.db", with: "herdofmacs.db"))
            if !fm.fileExists(atPath: destination.path) {
                try action("Migrate \(name)") { try fm.moveItem(at: file, to: destination) }
            }
        }
        let config = paths.config.appendingPathComponent("config.yaml")
        if !fm.fileExists(atPath: config.path) || !settings.missingMarketplaceSteps.isEmpty {
            try action("Repair config.yaml update steps") { print(try Self.repairConfiguration(paths)) }
        }
        // Exact pmset commands the enabled features apply; each is also allowed
        // without a password so `install --from-update` can reapply it.
        let pmset = Self.pmsetCommands(settings.features)
        let allowed = ["/usr/bin/powermetrics"] + pmset.map { (["/usr/bin/pmset"] + $0).joined(separator: " ") }
        // `sudo -n -l <command>` succeeds for any admin even when a password is
        // needed, so read the NOPASSWD rules from the listing instead.
        let passwordless = Self.passwordless((try? runner.output("sudo", ["-n", "-l"])) ?? "")
        let legacySudoers = sudoers.appendingPathComponent("macvitals")
        if !allowed.allSatisfy(passwordless.contains) || fm.fileExists(atPath: legacySudoers.path) {
            try action("Allow passwordless \(allowed.joined(separator: ", ")) for this user") {
                let temporary = fm.temporaryDirectory.appendingPathComponent("herd-sudoers-" + UUID().uuidString)
                defer { try? fm.removeItem(at: temporary) }
                try atomicWrite("\(NSUserName()) ALL=(root) NOPASSWD: \(allowed.joined(separator: ", "))\n", to: temporary)
                try sudo(["/usr/sbin/visudo", "-cf", temporary.path])
                try sudo(["/usr/bin/install", "-m", "0440", "-o", "root", "-g", "wheel", temporary.path, sudoers.appendingPathComponent("herdofmacs").path])
                if fm.fileExists(atPath: legacySudoers.path) { try sudo(["/bin/rm", "-f", legacySudoers.path]) }
            }
        }
        for arguments in pmset {
            try action("Set pmset \(arguments.joined(separator: " "))") { try sudo(["/usr/bin/pmset"] + arguments) }
        }
        let homebrewOwnsCommand = paths.app != nil
            && homebrewBin.appendingPathComponent("herd").resolvingSymlinksInPath() == paths.program.resolvingSymlinksInPath()
        for name in commandNames {
            let link = localBin.appendingPathComponent(name)
            if !homebrewOwnsCommand {
                try action("Link \(link.path) to Swift CLI") { try replaceLink(link, destination: paths.program) }
            } else if let old = try? fm.destinationOfSymbolicLink(atPath: link.path), old.hasSuffix("/herd") {
                try action("Remove \(link.path); Homebrew provides the command") { try fm.removeItem(at: link) }
            }
        }
        let topgrade = paths.home.appendingPathComponent(".config/topgrade.toml")
        try action("Link topgrade.toml (back up existing regular file)") {
            if fm.fileExists(atPath: topgrade.path), (try? fm.destinationOfSymbolicLink(atPath: topgrade.path)) == nil {
                try fm.moveItem(at: topgrade, to: URL(fileURLWithPath: topgrade.path + ".bak-" + UUID().uuidString))
            }
            try replaceLink(topgrade, destination: paths.repository.appendingPathComponent("topgrade.toml"))
        }
        let log = JobLog.path(home: paths.home, installing: true)
        try action("Create \(log)") { try JobLog.protect(URL(fileURLWithPath: log).deletingLastPathComponent()) }
        for job in jobs {
            let label = "\(Paths.label).\(job)"
            let destination = agents.appendingPathComponent(label + ".plist")
            let data = try plist(job)
            let changed = (try? Data(contentsOf: destination)) != data
            let loaded = (try? runner.output("launchctl", ["print", "\(domain)/\(label)"])) != nil
            if job == "update" && (fromUpdate || Updater.running(paths)) {
                print(fromUpdate && paths.app != nil ? "Leave the update job alone; the menu bar app renews it when no update runs"
                      : "Preserve running update job; re-run install after it finishes if its plist changed")
                continue
            }
            if job == "bot" && !settings.runsBot {
                if loaded { try action("Stop \(label)") { _ = try runner.output("launchctl", ["bootout", "\(domain)/\(label)"]) } }
                if fm.fileExists(atPath: destination.path) { try action("Remove \(destination.path)") { try fm.removeItem(at: destination) } }
                continue
            }
            if changed || !loaded {
                try action("Install and bootstrap \(label)") { try bootstrap(label, data, to: destination, loaded: loaded) }
            } else if job == "bot" {
                try action("Restart \(label)") { _ = try runner.output("launchctl", ["kickstart", "-k", "\(domain)/\(label)"]) }
            }
        }
        if let app = paths.app, !fromUpdate {
            try action("Show HerdOfMacs in the menu bar") { _ = try? runner.output("open", ["-g", app.path]) }
        }
        if attended && paths.app != nil && !fromUpdate {
            try action("Check App Management") {
                // Access can be granted later, so a failed check never fails the installation.
                do { print(try AppManagement(paths: paths, runner: runner).request().message) } catch { print("Check failed: \(error)") }
            }
        }
        print("\(dryRun ? "Plan complete" : "Installed"). Log: \(log); data: \(paths.data.path)")
    }
    private func bootstrap(_ label: String, _ data: Data, to destination: URL, loaded: Bool) throws {
        if loaded { _ = try runner.output("launchctl", ["bootout", "\(domain)/\(label)"]) }
        try data.write(to: destination, options: .atomic)
        var lastError: Error?
        for attempt in 0..<4 {
            do { _ = try runner.output("launchctl", ["bootstrap", domain, destination.path]); lastError = nil; break }
            catch { lastError = error; if attempt < 3 { Thread.sleep(forTimeInterval: Double(attempt + 1)) } }
        }
        if let lastError { throw lastError }
    }
    /// Brings the update job up to date, which `install --from-update` cannot do. The caller holds `update.lock`.
    /// Returns false while launchd still runs the job, because replacing it would stop it.
    func renewUpdateJob() throws -> Bool {
        let label = "\(Paths.label).update", file = paths.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
        guard let old = try? Data(contentsOf: file),
              let program = (try? PropertyListSerialization.propertyList(from: old, format: nil) as? [String: Any])?["ProgramArguments"] as? [String],
              program.first == jobProgram else { return true } // Removed, or another installation's.
        let data = try plist("update")
        guard data != old else { return true }
        // A job that someone turned off stays off.
        guard let state = try? runner.output("launchctl", ["print", "\(domain)/\(label)"]) else {
            try data.write(to: file, options: .atomic)
            return true
        }
        guard capture(#"^\s*pid = (\d+)"#, in: state) == nil else { return false }
        try bootstrap(label, data, to: file, loaded: true)
        return true
    }
    /// Undoes `run` for this installation only: a checkout leaves the app's jobs alone, and the reverse.
    func uninstall() throws {
        let fm = FileManager.default
        guard dryRun || !Updater.running(paths) else { throw VitalsError("An update is running; run herd uninstall again when it finishes") }
        for job in jobs {
            let label = "\(Paths.label).\(job)"
            let file = paths.home.appendingPathComponent("Library/LaunchAgents/\(label).plist")
            guard let data = try? Data(contentsOf: file) else { continue }
            let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            guard (plist?["ProgramArguments"] as? [String])?.first == jobProgram else {
                print("Keep \(label); another installation runs it")
                continue
            }
            if (try? runner.output("launchctl", ["print", "\(domain)/\(label)"])) != nil {
                try action("Stop \(label)") { _ = try runner.output("launchctl", ["bootout", "\(domain)/\(label)"]) }
            }
            try action("Remove \(file.path)") { try fm.removeItem(at: file) }
        }
        // What scripts/build-linux.sh packs beside the program. A checkout in the same folder holds more than the one file.
        let local = paths.home.appendingPathComponent(".local"), files = local.appendingPathComponent("lib/herdofmacs")
        if paths.repository.resolvingSymlinksInPath().path == files.resolvingSymlinksInPath().path,
           try fm.contentsOfDirectory(atPath: files.path) == ["config.example.yaml"] {
            for name in ["bash-completion/completions/herd", "fish/vendor_completions.d/herd.fish", "zsh/site-functions/_herd"] {
                let file = local.appendingPathComponent("share/" + name)
                let text = readText(file)
                // `print` until 0.13.0.
                guard ["herd completions", "herd print completions"].contains(where: { text.contains("made by `" + $0) }) else { continue }
                try action("Remove \(file.path)") { try fm.removeItem(at: file) }
            }
            try action("Remove \(files.path)") { try fm.removeItem(at: files) }
        }
        var built = Set<String>()
        for name in commandNames {
            let link = paths.home.appendingPathComponent(".local/bin/\(name)")
            if let target = try? fm.destinationOfSymbolicLink(atPath: link.path) {
                let inCheckout = target.hasSuffix("/bin/herd") && fm.fileExists(atPath: target.dropLast("bin/herd".count) + "Package.swift")
                guard target == paths.program.path || (paths.app == nil && inCheckout) else { continue }
                if inCheckout { built.insert(target) }
            } else {
                // `make install-bin` copies the program. Another tool's `herd` lacks this name.
                guard paths.app == nil, name == "herd", let data = try? Data(contentsOf: link, options: .mappedIfSafe),
                      data.range(of: Data("HERDOFMACS_CONFIG_DIR".utf8)) != nil else { continue }
            }
            try action("Remove \(link.path)") { try fm.removeItem(at: link) }
        }
        for program in built.sorted() {
            for file in [program, String(program.dropLast("herd".count)) + "apple-temps"]
            where fm.fileExists(atPath: file) || (try? fm.destinationOfSymbolicLink(atPath: file)) != nil {
                try action("Remove \(file)") { try fm.removeItem(atPath: file) }
            }
        }
        let kept = [paths.config, paths.data, URL(fileURLWithPath: JobLog.path(home: paths.home)).deletingLastPathComponent(), paths.home.appendingPathComponent(".config/topgrade.toml"), sudoers.appendingPathComponent("herdofmacs")]
            .map(\.path).filter(fm.fileExists)
        print("\(dryRun ? "Plan complete" : "Uninstalled"). Kept: \(kept.isEmpty ? "nothing" : kept.joined(separator: ", "))")
    }
    var commandNames: [String] { ["herd", "apple-temps"] + jobs.map { "herd-" + $0 } }
    var jobProgram: String { paths.app == nil ? paths.home.appendingPathComponent(".local/bin/herd").path : paths.program.path }
    var hasLegacyState: Bool {
        [paths.config, paths.data].contains { $0.lastPathComponent == "macvitals" } || paths.database.lastPathComponent == "macvitals.db"
    }
    /// Renames folders and the database once the old jobs have stopped.
    func moveLegacyState() throws -> Installer {
        let fm = FileManager.default
        var moved = self
        func move(_ old: URL) throws -> URL {
            guard old.lastPathComponent == "macvitals" else { return old }
            let new = old.deletingLastPathComponent().appendingPathComponent("herdofmacs")
            try action("Move \(old.path) to \(new.path)") {
                try fm.moveItem(at: old, to: new)
                // config.yaml and dotsecenv settings can hold paths into the old folder.
                try fm.createSymbolicLink(atPath: old.path, withDestinationPath: "herdofmacs")
            }
            return dryRun ? old : new
        }
        moved.paths.config = try move(paths.config)
        moved.paths.data = try move(paths.data)
        moved.paths.secretNamespace = "herdofmacs"
        let database = moved.paths.database
        if database.lastPathComponent == "macvitals.db" {
            try action("Rename macvitals.db to herdofmacs.db") {
                // The database goes last, so an interrupted rename resumes.
                for suffix in ["-journal", "-wal", "-shm", ""] where fm.fileExists(atPath: database.path + suffix) {
                    try fm.moveItem(atPath: database.path + suffix, toPath: database.deletingLastPathComponent().path + "/herdofmacs.db" + suffix)
                }
            }
        }
        return moved
    }
    func sudo(_ arguments: [String]) throws {
        let asks = attended && !fromUpdate
        let result = try runner.run(Invocation(executable: "sudo", arguments: (asks ? [] : ["-n"]) + arguments, timeout: 120, interactive: asks))
        guard result.succeeded else { throw VitalsError("sudo failed (\(result.status)). " + (attended ? "" : (promptRefusal().map { $0 + ", not even the sudo password. " } ?? "")) + "Run herd install in a terminal.") }
    }
    func replaceLink(_ link: URL, destination: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: link.path) || (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil {
            guard (try? fm.destinationOfSymbolicLink(atPath: link.path)) != nil else { throw VitalsError("Refusing to replace regular file \(link.path)") }
            try fm.removeItem(at: link)
        }
        try fm.createSymbolicLink(at: link, withDestinationURL: destination)
    }
    func plist(_ job: String) throws -> Data {
        let file = paths.repository.appendingPathComponent("launchd/\(Paths.label).\(job).plist")
        var text = try String(contentsOf: file, encoding: .utf8)
        for (key, value) in settings.schedule { text = text.replacingOccurrences(of: "@UPDATE_\(key.uppercased())@", with: "\(value)") }
        guard var plist = try PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any] else { throw VitalsError("Invalid launchd template") }
        plist["ProgramArguments"] = [jobProgram, "run", job]
        for key in ["StandardOutPath", "StandardErrorPath"] { plist[key] = JobLog.path(home: paths.home, installing: true) }
        // System Settings then lists the jobs under the app's name.
        if paths.app != nil { plist["AssociatedBundleIdentifiers"] = "\(Paths.label).app" }
        plist["EnvironmentVariables"] = ["HERDOFMACS_DIR": paths.repository.path, "HERDOFMACS_CONFIG_DIR": paths.config.path, "HERDOFMACS_DATA_DIR": paths.data.path,
                                         JobLog.variable: job]
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }
}

extension Installer {
    static func repairConfiguration(_ paths: Paths) throws -> String {
        let lock = try JobLock(paths.config.appendingPathComponent("config.lock"))
        defer { withExtendedLifetime(lock) {} }
        let file = paths.config.appendingPathComponent("config.yaml").resolvingSymlinksInPath()
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else {
            let example = try String(contentsOf: paths.repository.appendingPathComponent("config.example.yaml"), encoding: .utf8)
            _ = try Settings.parse(example)
            try atomicWrite(example, to: file)
            return "Created \(file.path) from config.example.yaml."
        }
        let text = try String(contentsOf: file, encoding: .utf8)
        let missing = try Settings.parse(text).missingMarketplaceSteps
        guard !missing.isEmpty else { return "Configuration already permits marketplace updates; no changes needed." }
        guard var node = try Yams.compose(yaml: text), node["update"]?["tools"]?.sequence != nil else {
            throw VitalsError("Cannot repair update.tools; config.yaml must contain a YAML list.")
        }
        for step in missing { node["update"]?["tools"]?.sequence?.append(Node(step)) }
        let updated = try Yams.serialize(node: node)
        guard try Settings.parse(updated).missingMarketplaceSteps.isEmpty else {
            throw VitalsError("Cannot enable marketplace steps in config.yaml; the original file is unchanged.")
        }
        let backup = file.appendingPathExtension("bak-" + UUID().uuidString)
        try fm.copyItem(at: file, to: backup)
        try atomicWrite(updated, to: file)
        return "Enabled \(missing.joined(separator: ", ")) in \(file.path). Backup: \(backup.path)"
    }

    /// pmset arguments for the enabled features, in a fixed order.
    static func pmsetCommands(_ features: Settings.Features?) -> [[String]] {
        var commands: [[String]] = []
        if features?.prevent_sleep == true { commands.append(["-a", "sleep", "0"]) }
        // Power back on by itself after a power failure. With FileVault on,
        // the Mac still waits at the unlock screen until someone logs in.
        if features?.restart_after_power_loss == true { commands.append(["-a", "autorestart", "1"]) }
        return commands
    }
    /// Commands `sudo -n -l` lists under NOPASSWD rules.
    static func passwordless(_ listing: String) -> Set<String> {
        var commands = Set<String>()
        // sudo wraps rules at 80 columns when stdout is a file (as in
        // ProcessRunner), indenting continuation lines by 8 spaces.
        let unwrapped = listing.replacingOccurrences(of: "\n        ", with: " ")
        for line in unwrapped.components(separatedBy: "\n") {
            guard let range = line.range(of: "NOPASSWD:") else { continue }
            for command in line[range.upperBound...].split(separator: ",") {
                commands.insert(command.trimmingCharacters(in: .whitespaces))
            }
        }
        return commands
    }
}
