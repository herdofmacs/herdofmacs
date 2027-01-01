import Foundation
import Yams

struct Settings: Decodable {
    struct Features: Decodable { var prevent_sleep: Bool?; var restart_after_power_loss: Bool? }
    struct Temperature: Decodable { var warn_avg: Double?; var consecutive: Int?; var realert_seconds: Int? }
    struct Swap: Decodable { var degraded_gib: Double?; var critical_gib: Double? }
    struct Energy: Decodable { var price_per_kwh: Double?; var currency: String? }
    struct Schedule: Decodable { var weekday: Int?; var hour: Int?; var minute: Int? }
    struct Restart: Decodable { var label: String?; var command: String?; var check: String? }
    struct Update: Decodable {
        var schedule: Schedule?; var timeout_minutes: Double?; var tools: [String]?
        var restart: [Restart]?; var self_update: Bool?
    }
    struct Remote: Decodable { var enabled: Bool?; var projects_dir: String?; var worktree: String?; var max_sessions: Int? }
    struct Telegram: Decodable {
        var enabled: Bool?; var role: String?
        var token_secret: String?; var chat_id_secret: String?
        var dotsecenv_config: String?; var dotsecenv_vault: String?; var gpg_home: String?
    }
    struct AuthRestart: Decodable {
        var dotsecenv_config: String?; var dotsecenv_vault: String?; var gpg_home: String?
    }
    struct Ntfy: Decodable { var topic: String }
    struct Tailscale: Decodable { var auto_restart: Bool? }
    struct Log: Decodable { var rotate_every: String?; var keep: String? }
    var machine_name: String?
    var features: Features?
    var tempwatch: Temperature?
    var swap: Swap?
    var energy: Energy?
    var update: Update?
    var remote_control: Remote?
    var telegram: Telegram?
    var authrestart: AuthRestart?
    var ntfy: Ntfy?
    var tailscale: Tailscale?
    var log: Log?
    /// Nil when the text is not valid, which `parse` refuses.
    var logInterval: TimeInterval? { Self.duration(log?.rotate_every ?? "1d") }
    var logKeep: TimeInterval? { Self.duration(log?.keep ?? "8d") }
    static func duration(_ text: String) -> TimeInterval? {
        guard text.range(of: #"\A[1-9][0-9]{0,2}[hd]\z"#, options: .regularExpression) != nil, let count = Double(text.dropLast()) else { return nil }
        return count * (text.hasSuffix("d") ? 86400 : 3600)
    }
    var tailscaleAutoRestart: Bool { tailscale?.auto_restart ?? false }
    var missingMarketplaceSteps: [String] {
        guard let tools = update?.tools, !tools.isEmpty else { return [] }
        return ["claude_code_plugins", "custom_commands"].filter { !tools.contains($0) }
    }
    var marketplaceWarning: String? {
        let missing = missingMarketplaceSteps
        guard !missing.isEmpty else { return nil }
        return "update.tools excludes marketplace steps: \(missing.joined(separator: ", ")). Run herd check config --repair to enable them."
    }
    var warnAverage: Double { tempwatch?.warn_avg ?? 85 }
    var consecutive: Int { tempwatch?.consecutive ?? 2 }
    var realert: Int { tempwatch?.realert_seconds ?? 1800 }
    var swapDegraded: Double { swap?.degraded_gib ?? 16 }
    var swapCritical: Double { swap?.critical_gib ?? swapDegraded * 2 }
    var energyPrice: Double { energy?.price_per_kwh ?? 0.3623 }
    var currency: String { energy?.currency ?? "€" }
    var updateTimeout: Double { max(60, (update?.timeout_minutes ?? 60) * 60) }
    var telegramEnabled: Bool { telegram?.enabled ?? true }
    var remoteControlEnabled: Bool { remote_control?.enabled ?? true }
    var worktreeMode: String { remote_control?.worktree ?? "always" }
    var sessionLimit: Int { remote_control?.max_sessions ?? 5 }
    var schedule: [String: Int] { ["Weekday": update?.schedule?.weekday ?? 0, "Hour": update?.schedule?.hour ?? 4, "Minute": update?.schedule?.minute ?? 0] }
    var machineName: String { machine_name ?? Host.current().localizedName ?? ProcessInfo.processInfo.hostName }
    /// The gateway reads the bot's messages and passes commands on to the clients. A notifier only sends alerts.
    enum TelegramRole: String { case gateway, client, notifier }
    /// Without a role, this Mac reads the bot's messages for itself only.
    var telegramRole: TelegramRole? { telegram?.role.flatMap(TelegramRole.init) }
    var runsBot: Bool { telegramEnabled && telegramRole != .notifier }
    static func parse(_ text: String) throws -> Settings {
        let settings: Settings
        do { settings = try YAMLDecoder().decode(Settings.self, from: text.isEmpty ? "{}" : text) }
        catch DecodingError.dataCorrupted(let context) where context.underlyingError is YamlError {
            // Yams quotes the offending line, which can hold the ntfy topic.
            let location = context.underlyingError.flatMap { capture(#"^(\d+:\d+): error"#, in: "\($0)") }
            throw VitalsError("config.yaml is not valid YAML" + (location.map { " (line:column \($0))" } ?? ""))
        }
        guard settings.warnAverage.isFinite, settings.warnAverage > 0, settings.warnAverage < 150,
              settings.consecutive > 0, settings.realert >= 0, settings.sessionLimit > 0,
              ["always", "named", "never"].contains(settings.worktreeMode),
              (0...6).contains(settings.schedule["Weekday"]!), (0...23).contains(settings.schedule["Hour"]!),
              (0...59).contains(settings.schedule["Minute"]!), settings.updateTimeout.isFinite else {
            throw VitalsError("Invalid temperature thresholds, session settings, or update schedule in config.yaml")
        }
        guard settings.swapDegraded > 0, settings.swapCritical > settings.swapDegraded, settings.swapCritical.isFinite else {
            throw VitalsError("swap.degraded_gib in config.yaml must be above 0, and swap.critical_gib above it")
        }
        guard settings.energyPrice >= 0, settings.energyPrice.isFinite, (1...8).contains(settings.currency.count),
              settings.currency.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw VitalsError("energy.price_per_kwh in config.yaml must be 0 or more, and energy.currency 1 to 8 characters")
        }
        guard settings.logInterval != nil, settings.logKeep != nil else {
            throw VitalsError("log.rotate_every and log.keep in config.yaml must be 1 to 999 hours or days, such as 12h or 8d")
        }
        if let role = settings.telegram?.role, TelegramRole(rawValue: role) == nil {
            throw VitalsError("telegram.role in config.yaml must be gateway, client or notifier")
        }
        for name in [settings.telegram?.token_secret, settings.telegram?.chat_id_secret].compactMap({ $0 }) {
            try validateSecretReference(name)
        }
        for path in [settings.telegram?.dotsecenv_config, settings.telegram?.dotsecenv_vault, settings.telegram?.gpg_home,
                     settings.authrestart?.dotsecenv_config,
                     settings.authrestart?.dotsecenv_vault, settings.authrestart?.gpg_home].compactMap({ $0 }) {
            guard (path.hasPrefix("/") || path.hasPrefix("~/")), path.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw VitalsError("Credential paths must be absolute or start with ~/")
            }
        }
        if let topic = settings.ntfy?.topic, topic.range(of: #"\A[A-Za-z0-9_-]{1,64}\z"#, options: .regularExpression) == nil {
            // The topic works like a password; never echo it.
            throw VitalsError("ntfy.topic in config.yaml must be 1 to 64 characters from A-Z a-z 0-9 _ -")
        }
        return settings
    }
    static func validateSecretReference(_ name: String) throws {
        guard !name.isEmpty, name.utf8.count <= 256,
              name.range(of: #"\A(?:[A-Za-z][A-Za-z0-9_]*::)?[A-Za-z_][A-Za-z0-9_.]*\z"#, options: .regularExpression) != nil else {
            throw VitalsError("Secret references must be dotsecenv key names, not secret values")
        }
    }
    /// Changes one line, because writing the parsed YAML back would drop the user's comments.
    static func settingTailscaleAutoRestart(_ on: Bool, in text: String) throws -> String {
        var lines = text.components(separatedBy: "\n")
        func matches(_ line: String, _ pattern: String) -> Bool { line.range(of: pattern, options: .regularExpression) != nil }
        if let section = lines.firstIndex(where: { matches($0, #"^tailscale:\s*(#.*)?$"#) }) {
            let end = lines[(section + 1)...].firstIndex { matches($0, #"^[^\s#]"#) } ?? lines.count
            if let line = lines[section..<end].firstIndex(where: { matches($0, #"^\s+auto_restart:"#) }) {
                lines[line] = lines[line].replacingOccurrences(of: #"(auto_restart:)[^#]*?(\s+#.*)?$"#, with: "$1 \(on)$2", options: .regularExpression)
            } else { lines.insert("  auto_restart: \(on)", at: section + 1) }
        } else if try parse(text).tailscale == nil {
            while lines.last?.isEmpty == true { lines.removeLast() }
            lines += ["", "tailscale:", "  auto_restart: \(on)", ""]
        }
        let updated = lines.joined(separator: "\n")
        guard (try? parse(updated))?.tailscaleAutoRestart == on else {
            throw VitalsError("Cannot change tailscale.auto_restart in config.yaml; the file is unchanged. Set it to \(on) by hand.")
        }
        return updated
    }
    static func setTailscaleAutoRestart(_ on: Bool, _ paths: Paths) throws {
        let lock = try JobLock(paths.config.appendingPathComponent("config.lock"))
        defer { withExtendedLifetime(lock) {} }
        let file = paths.config.appendingPathComponent("config.yaml").resolvingSymlinksInPath()
        let text = FileManager.default.fileExists(atPath: file.path) ? try String(contentsOf: file, encoding: .utf8) : ""
        try atomicWrite(settingTailscaleAutoRestart(on, in: text), to: file)
    }
    static func load(_ paths: Paths) throws -> Settings {
        let file = paths.config.appendingPathComponent("config.yaml")
        return try parse(FileManager.default.fileExists(atPath: file.path) ? String(contentsOf: file, encoding: .utf8) : "{}")
    }
}
