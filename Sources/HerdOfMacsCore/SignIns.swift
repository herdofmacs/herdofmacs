import Foundation

struct SignIns {
    let paths: Paths
    let runner: Running
    var environment = ProcessInfo.processInfo.environment
    var now = Date()
    var timeZone = TimeZone.current
    func claude() -> String {
        let binary = Sessions.binary("claude", home: paths.home, environment: environment)
        guard let json = try? runner.run(Invocation(executable: binary, arguments: ["auth", "status", "--json"], timeout: 15)),
              let state = commandJSON(json.output), let loggedIn = state["loggedIn"] as? Bool else { return "⚠️ Status unavailable" }
        guard loggedIn else { return "🔴 Signed out · Run claude auth login" }
        let text = (try? runner.run(Invocation(executable: binary, arguments: ["auth", "status", "--text"], timeout: 15)))?.output ?? ""
        let latest = (state["loginExpiresAt"] as? String).flatMap(Self.parseISO)
        // Claude can end the sign-in before the deadline in its JSON response.
        let pattern = #"Sign-in ends:\s*between (\d{4}-\d{2}-\d{2}) and (\d{4}-\d{2}-\d{2})"#
        let range = capture(pattern, in: text, group: 1).flatMap { first in capture(pattern, in: text, group: 2).map { (first, $0) } }
        guard let end = latest ?? range.flatMap({ day($0.1) }) else { return "✅ Signed in · No end date reported" }
        if latest.map({ $0 <= now }) ?? (calendarDays(from: now, to: end) < 0) {
            return "🔴 Expired \(format(end)) · Run claude auth login"
        }
        let earliest = range.flatMap { day($0.0) } ?? end
        let icon = calendarDays(from: now, to: earliest) <= 6 ? "⚠️" : "✅"
        let when = range.map { "between \($0.0) and \($0.1)" } ?? "by \(format(end))"
        return "\(icon) Signed in · Log in again \(when)"
    }

    func codex(detail: Bool = false) -> String {
        let binary = Sessions.binary("codex", home: paths.home, environment: environment)
        guard let status = try? runner.run(Invocation(executable: binary, arguments: ["login", "status"], timeout: 15)) else {
            return "⚠️ Status unavailable"
        }
        let line = status.output.lowercased()
        if line.contains("not logged in") { return "🔴 Signed out · Run codex login" }
        if line.contains("login expired") || line.contains("session expired") { return "🔴 Expired · Run codex login" }
        guard status.succeeded, line.contains("logged in") else { return "⚠️ Status unavailable" }
        // Never echo CLI output. It can include account details and masked keys.
        if line.contains("api key") { return "✅ Signed in · API key" }
        guard line.contains("chatgpt") else { return "✅ Signed in" }
        let summary = "✅ Signed in · ChatGPT · Auto-renews"
        guard detail else { return summary }
        let home = environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) } ?? paths.home.appendingPathComponent(".codex")
        guard let data = try? Data(contentsOf: home.appendingPathComponent("auth.json")),
              let auth = try? JSONDecoder().decode(CodexAuth.self, from: data) else { return summary }
        var details = [summary]
        if let refreshed = auth.last_refresh.flatMap(Self.parseISO) {
            details.append("Renewed \(format(refreshed))")
        }
        if let expiry = auth.tokens?.access_token.flatMap(Self.jwtExpiry) {
            details.append(expiry > now ? "Token valid until \(format(expiry))" : "⚠️ Token expired \(format(expiry))")
        }
        return details.joined(separator: " · ")
    }

    struct CodexAuth: Decodable {
        struct Tokens: Decodable { var access_token: String? }
        var last_refresh: String?
        var tokens: Tokens?
    }

    static func parseISO(_ text: String) -> Date? {
        // Drop fractional seconds of any precision (Codex writes microseconds).
        let trimmed = text.replacingOccurrences(of: #"\.\d+"#, with: "", options: .regularExpression)
        return ISO8601DateFormatter().date(from: trimmed)
    }
    /// The `exp` claim of a JWT. The signature isn't checked: this is only a display date.
    static func jwtExpiry(_ token: String) -> Date? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let exp = claims["exp"] as? Double else { return nil }
        return Date(timeIntervalSince1970: exp)
    }

    func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }
    func format(_ date: Date) -> String { formatter().string(from: date) }
    func day(_ text: String) -> Date? { formatter().date(from: text) }
    /// Calendar days between two dates, so counts match the dates shown beside them.
    func calendarDays(from start: Date, to end: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.dateComponents([.day], from: calendar.startOfDay(for: start), to: calendar.startOfDay(for: end)).day ?? 0
    }
}
