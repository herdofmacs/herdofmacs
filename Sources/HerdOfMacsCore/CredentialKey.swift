import Foundation

/// Expiry of the GPG key dotsecenv logs in with to read the Telegram
/// secrets (telegram.dotsecenv_config / telegram.gpg_home). Once it
/// expires, unattended jobs can no longer send alerts, so /read_status reports
/// it and the health check warns ahead of time.
struct CredentialKey {
    let home: URL
    let settings: Settings
    let runner: Running
    var now = Date()
    /// Warn when the key expires within this many days.
    static let warnDays = 30

    struct Expiry: Equatable {
        let fingerprint: String
        /// nil: the key does not expire.
        let date: Date?
    }

    private func path(_ value: String) -> String {
        value.hasPrefix("~/") ? home.path + "/" + value.dropFirst(2) : value
    }

    /// Fingerprint from the `login:` block of the dotsecenv config.
    func fingerprint() -> String? {
        guard settings.telegramEnabled else { return nil }
        let config = path(settings.telegram?.dotsecenv_config ?? "~/.config/dotsecenv/config")
        return capture(#"(?m)^login:\s*\n\s+fingerprint:\s*([0-9A-Fa-f]{40})\s*$"#, in: readText(URL(fileURLWithPath: config)))?.uppercased()
    }

    /// Earliest expiry of the primary key and its usable encryption subkeys.
    func expiry() -> Expiry? {
        guard let fingerprint = fingerprint() else { return nil }
        let gpgHome = path(settings.telegram?.gpg_home ?? "~/.gnupg")
        guard let result = try? runner.run(Invocation(executable: "gpg", arguments: [
            "--homedir", gpgHome, "--batch", "--with-colons", "--fixed-list-mode", "--list-keys", fingerprint], timeout: 15)),
              result.succeeded else { return nil }
        return Self.parse(result.output, fingerprint: fingerprint)
    }

    /// Parses `gpg --with-colons --fixed-list-mode` output: field 2 is the
    /// validity, field 7 the expiry (epoch seconds, empty for none) and
    /// field 12 the capabilities.
    static func parse(_ output: String, fingerprint: String) -> Expiry? {
        var expiries: [Date?] = []
        var sawPrimary = false
        for line in output.components(separatedBy: "\n") {
            let fields = line.components(separatedBy: ":")
            guard fields.count > 11, ["pub", "sub"].contains(fields[0]) else { continue }
            if fields[0] == "pub" { sawPrimary = true }
            // Revoked or disabled parts don't count; an expired one does.
            if ["r", "d", "i"].contains(fields[1]) { continue }
            if fields[0] == "sub" && !fields[11].contains("e") { continue }
            expiries.append(Double(fields[6]).map { Date(timeIntervalSince1970: $0) })
        }
        guard sawPrimary, !expiries.isEmpty else { return nil }
        let dates = expiries.compactMap { $0 }
        return Expiry(fingerprint: fingerprint, date: dates.min())
    }

    func days(until date: Date) -> Int {
        Int((date.timeIntervalSince(now) / 86400).rounded(.down))
    }

    private func short(_ fingerprint: String) -> String {
        "\(fingerprint.prefix(8))…\(fingerprint.suffix(8))"
    }

    private func format(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    func report() -> String {
        guard settings.telegramEnabled else { return "Off" }
        guard let expiry = expiry() else { return "⚠️ Key expiry unavailable" }
        guard let date = expiry.date else { return "✅ Key does not expire" }
        let left = days(until: date)
        if date <= now { return "🔴 Key expired \(format(date))" }
        return (left < Self.warnDays ? "⚠️ " : "✅ ") + "Key expires \(format(date))"
    }

    /// Health check warning when the key expires within warnDays, or nil.
    /// Unknown expiry isn't a warning here: /read_status shows it.
    func warning() -> String? {
        guard let expiry = expiry(), let date = expiry.date else { return nil }
        let left = days(until: date)
        if date <= now { return "Telegram key \(short(expiry.fingerprint)) expired \(format(date))" }
        guard left < Self.warnDays else { return nil }
        return "Telegram key \(short(expiry.fingerprint)) expires \(format(date)) (in \(left) day\(left == 1 ? "" : "s"))"
    }
}
