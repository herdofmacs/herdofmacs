import Foundation

/// Checks whether this machine can log in to another one the way sessions do: with the user's SSH settings, and no prompt.
struct SSHLogin {
    enum Problem: Equatable {
        case unknownHostKey, changedHostKey, refused, unreachable(String)
        func text(_ login: String) -> String {
            let host = login.components(separatedBy: "@").last!
            switch self {
            case .unknownHostKey: return "\(host) is not trusted yet: SSH does not know its host key"
            case .changedHostKey: return "The host key of \(host) changed. That happens when a machine is reinstalled, and also when another one answers for it. If you expected it, run ssh-keygen -R \(host) and try again"
            case .refused: return "\(host) answers, but accepts none of this machine's SSH keys for \(login)"
            case .unreachable(let reason): return "\(host) does not answer: \(reason)"
            }
        }
    }
    /// A public key that can log in without asking for its passphrase, unless `unlock` says how to get there.
    struct Key: Equatable {
        let type: String, blob: String, comment: String, source: String
        var unlock: String?
        var line: String { "\(type) \(blob) \(comment)" }
        var label: String { type + (comment.isEmpty ? "" : " " + comment) }
        init?(_ line: String, source: String, unlock: String? = nil) {
            let fields = line.split(maxSplits: 2, whereSeparator: \.isWhitespace).map(String.init)
            guard fields.count >= 2, Data(base64Encoded: fields[1]) != nil else { return nil }
            type = fields[0]; blob = fields[1]; comment = fields.count > 2 ? fields[2] : ""; self.source = source; self.unlock = unlock
        }
    }
    let runner: Running, home: URL

    func problem(_ login: String) throws -> Problem? {
        let result = try runner.run(Invocation(executable: "ssh", arguments: RemoteSessions.options + ["--", login, "true"], timeout: 30))
        if result.succeeded { return nil }
        guard result.status == 255 else { return .refused }
        if result.output.contains("IDENTIFICATION HAS CHANGED") { return .changedHostKey }
        if result.output.contains("Host key verification failed") || result.output.contains("host key is known") { return .unknownHostKey }
        if result.output.contains("Permission denied") || result.output.contains("Too many authentication failures") { return .refused }
        return .unreachable(result.output.split(separator: "\n").last.map(String.init) ?? "no reason given")
    }
    /// SSH shows the fingerprint and asks. It offers no key, so nothing logs in yet.
    func askToTrust(_ login: String) throws {
        _ = try runner.run(Invocation(executable: "ssh", arguments: ["-o", "StrictHostKeyChecking=ask", "-o", "PreferredAuthentications=none", "-o", "ConnectTimeout=5", "--", login, "true"],
                                      timeout: 300, interactive: true))
    }
    /// The keys in the SSH agent and the default ones in ~/.ssh.
    func keys(except excluded: Set<String> = []) throws -> [Key] {
        var keys: [Key] = []
        let agent = try runner.run(Invocation(executable: "ssh-add", arguments: ["-L"], timeout: 15))
        if agent.succeeded { keys = agent.output.split(separator: "\n").compactMap { Key(String($0), source: "SSH agent") } }
        let defaults = try runner.run(Invocation(executable: "ssh", arguments: ["-G", "-F", "/dev/null", "localhost"], timeout: 15))
        for line in defaults.output.split(separator: "\n") where line.hasPrefix("identityfile ") {
            let name = String(line.dropFirst("identityfile ".count)), path = credentialPath(name, home: home)
            guard FileManager.default.fileExists(atPath: path) else { continue }
            let open = try runner.run(Invocation(executable: "ssh-keygen", arguments: ["-y", "-P", "", "-f", path], timeout: 15))
            let text = readText(URL(fileURLWithPath: path + ".pub"))
            if let key = Key(text.isEmpty && open.succeeded ? open.output : text, source: name, unlock: open.succeeded ? nil : "ssh-add \(name)") { keys.append(key) }
        }
        var seen = excluded
        return keys.filter { seen.insert($0.blob).inserted }
    }
    /// Asks for the account's password once, on the terminal.
    func install(_ key: Key, on login: String) throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("herd-key-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("key.pub")
        try atomicWrite(key.line + "\n", to: file)
        // `-f`, because a key from the agent has no private file to check.
        let result = try runner.run(Invocation(executable: "ssh-copy-id", arguments: ["-f", "-i", file.path, login], timeout: 300, interactive: true))
        guard result.succeeded else { throw VitalsError("ssh-copy-id could not install the key for \(login) (status \(result.status)). Nothing else was changed. Check the password, and that the machine lets you log in with one.") }
    }
    /// Rebooting reads no SSH settings, so the name must be the real one.
    func checkName(user: String, host: String) throws {
        let settings = try runner.run(Invocation(executable: "ssh", arguments: ["-G", "--", "\(user)@\(host)"], timeout: 15)).output.split(separator: "\n")
        func value(_ name: String) -> String? { settings.first { $0.hasPrefix(name + " ") }.map { String($0.dropFirst(name.count + 1)) } }
        if let name = value("hostname"), name.lowercased() != host.lowercased() {
            throw VitalsError("\(host) is a name from your SSH settings, and rebooting does not read those. Add the machine by its real name: \(user)@\(name)")
        }
        if let port = value("port"), port != "22" { throw VitalsError("Your SSH settings use port \(port) for \(host), and rebooting works only on port 22. Add --disallow-rebooting to use it for sessions.") }
    }
}
