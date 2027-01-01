import Foundation

/// The SSH logins behind `machine`: what `herd add machine` saved, and the hosts that answered a `--machine`.
struct SavedMachines {
    let restart: AuthRestart
    /// From `session_hosts`, as typed.
    let answered: [String]

    private static func host(_ login: String) -> String { login.components(separatedBy: "@").last!.lowercased() }

    /// Reads only what was saved here and the names in the vault: it opens no connection and decrypts nothing.
    func list() throws -> String {
        let targets = try restart.targets().sorted { $0.host < $1.host }, added = Set(targets.map { $0.host.lowercased() })
        let others = answered.filter { !added.contains(Self.host($0)) }
        guard !targets.isEmpty || !others.isEmpty else { return "No machines yet. Add one: herd add machine --interactive" }
        var names: Result<Set<String>, Error>?
        if targets.contains(where: { $0.passwordSecret != nil }) { names = Result { try restart.secretNames() } }
        var blocks = targets.map { describe($0, names) }
        if !others.isEmpty { blocks.append("Used with --machine, not added: " + others.joined(separator: ", ")) }
        return blocks.joined(separator: "\n\n")
    }
    func describe(_ target: AuthRestart.Target, _ names: Result<Set<String>, Error>? = nil) -> String {
        var rows = [("login", answered.contains { Self.host($0) == target.host.lowercased() } ? "yes" : "not checked; try herd list sessions --machine \(target.host)")]
        let last = target.lastRestart.map { " · last accepted \(stamp($0))" } ?? ""
        switch target.reboot ?? .filevault {
        case _ where !target.canReboot: rows.append(("reboot", "no"))
        case .plain: rows.append(("reboot", "yes" + last))
        case .filevault: rows += [("reboot", "yes, past FileVault" + last), ("password", password(target, names))]
        }
        return (["\(target.user)@\(target.host)"] + rows.map { "  " + $0.0.padding(toLength: 10, withPad: " ", startingAt: 0) + $0.1 }).joined(separator: "\n")
    }
    private func password(_ target: AuthRestart.Target, _ names: Result<Set<String>, Error>?) -> String {
        guard let reference = target.passwordSecret else { return "asked at each reboot" }
        let place = "\(restart.vaultName) · \(reference)"
        switch names {
        case nil: return place
        case .success(let found): return place + (found.contains(reference) ? "" : " · missing from this vault")
        case .failure(let error): return place + " · the vault cannot be read: " + ((error as? SecretFailure)?.reason ?? "\(error)")
        }
    }
}
