import Foundation

/// `herd remove machine`: takes this machine's access away on the other one, then forgets it here.
struct MachineRemoval {
    let paths: Paths
    let settings: Settings
    let runner: Running
    var secrets: SecretCapturing = SecretProcess()
    var send: ([String], Data, URL) -> Int32 = SecretInputProcess(timeout: 300).send
    var choose: ([String], [String], String) throws -> Int = { try promptForChoice($0, notes: $1, question: $2) }
    var say: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    var canAsk = promptRefusal() == nil
    /// `session_hosts`: the hosts that answered a `--machine`, and how to drop one.
    var answered: [String] = []
    var forget: (String) -> Void = { _ in }

    private var restart: AuthRestart { AuthRestart(paths: paths, settings: settings, secrets: secrets) }

    func run(host given: String?, force: Bool) throws -> String {
        let targets = try restart.targets(), added = targets.map { $0.host.lowercased() }
        let others = answered.filter { !added.contains(SavedMachines.host($0)) }
        let names = added + others
        guard given != nil || !names.isEmpty else { throw VitalsError("There is no machine to remove. For a Mac in the Telegram chat, run herd remove client.") }
        let host = SavedMachines.host(try given ?? names[choose(names, [], "Remove which machine?")])
        guard let target = targets.first(where: { $0.host.lowercased() == host }) else {
            guard others.contains(where: { SavedMachines.host($0) == host }) else {
                throw VitalsError("\(host) is not a machine that you added. See them with herd list machines. To remove a Mac from the Telegram chat, run herd remove client.")
            }
            forget(host)
            return "Forgot \(host). herd never set anything up there, so nothing changed on it."
        }
        let login = "\(target.user)@\(target.host)", vaultName = restart.vaultName
        let rebootKey = SSHLogin.Key(readText(URL(fileURLWithPath: restart.keyFile(target.host).path + ".pub")), source: "")?.blob
        let loginKey = target.installedKey?.components(separatedBy: " ").last
        // A name that the user chose is the user's secret, and another machine can share it.
        let secret = target.passwordSecret.flatMap { name in
            name == (try? AuthRestartSetup.reference(for: target.host)) && !targets.contains { $0.host != target.host && $0.passwordSecret == name } ? name : nil
        }
        let changesTarget = target.canReboot || rebootKey != nil || loginKey != nil
        if canAsk {
            var there: [String] = []
            if target.canReboot || rebootKey != nil { there.append("this machine's reboot key, and the sudo rule if no other machine uses it") }
            if loginKey != nil { there.append("the login key that herd installed") }
            say("\nRemoves on \(target.host):\n  " + (there.isEmpty ? "nothing" : there.joined(separator: "\n  "))
                + (loginKey == nil ? "\n  Your own SSH key stays, so you can still log in there." : "")
                + "\nRemoves here:\n  the saved machine" + (rebootKey == nil ? "" : " and its reboot key") + (secret.map { "\n  the password in \(vaultName), \($0)" } ?? ""))
            guard try choose(["Yes", "No"], [], "Remove \(target.host)?") == 0 else { return "Nothing was changed." }
        }
        let lock = try JobLock(restart.lockFile)
        defer { withExtendedLifetime(lock) {} }

        var notes: [String] = []
        if changesTarget, let problem = try SSHLogin(runner: runner, home: paths.home).problem(login) {
            let reason = problem.text(login)
            if !force {
                guard canAsk else { throw VitalsError("\(reason). Nothing was changed. If it is only offline, run this again when it is back. If it was wiped or is gone, add --force to forget it here.") }
                say("\n\(reason).\nIf it is only offline, its keys still work when it is back, also after you forget it here.")
                guard try choose(["It is offline: keep everything", "It was wiped or is gone: forget it here"], [], "What happened to \(target.host)?") == 1 else {
                    return "Nothing was changed. Run herd remove machine \(target.host) again when it is back."
                }
            }
            notes.append("Nothing was removed on \(target.host), because herd could not log in.")
        } else if changesTarget {
            try clean(target, login, rebootKey ?? "", loginKey ?? "")
            if target.canReboot && rebootKey == nil { notes.append("The reboot key's file was missing here. Delete this machine's line that ends in herdofmacs-authrestart from ~/.ssh/authorized_keys on \(target.host) by hand.") }
        }

        try restart.forget(target.host)
        forget(target.host)
        if let kept = target.passwordSecret, secret == nil { notes.append("Kept \(kept) in \(vaultName): herd did not name it, or another machine uses it.") }
        if let secret {
            let config = settings.authrestart
            do { try forgetSecret(secret, home: paths.home, config: config?.dotsecenv_config, vault: restart.vaultPath, gpgHome: config?.gpg_home) } catch {
                throw VitalsError("Removed \(target.host), but its password is still in the vault: \(error)\nDelete it with: dotsecenv --vault \(vaultName) secret forget \(secret)")
            }
        }
        return (["Removed \(target.host)."] + notes).joined(separator: "\n")
    }

    /// The sudo rule goes first and the keys last, so a failure leaves a login to try again with.
    private func clean(_ target: AuthRestart.Target, _ login: String, _ rebootKey: String, _ loginKey: String) throws {
        func arguments(_ authentication: String) -> [String] {
            AuthRestartSetup.sshArguments(login, AuthRestartSetup.remoteCommand(Self.script, [rebootKey, loginKey, authentication]), terminal: authentication == "terminal")
        }
        let result = try runner.run(Invocation(executable: "ssh", arguments: arguments("none"), timeout: 60))
        if result.succeeded { return }
        guard result.output.contains("herd:needs-password") else { throw VitalsError("Could not remove the keys on \(target.host) (status \(result.status)): \(result.output.suffix(500))\nNothing was changed here.") }
        var reason = "no password is stored"
        if let reference = target.passwordSecret {
            do {
                var input = Data((try restart.secret(reference) + "\n").utf8)
                defer { input.resetBytes(in: input.startIndex..<input.endIndex) }
                if send(arguments("stdin"), input, paths.home) == 0 { return }
                reason = "the stored one did not work"
            } catch { reason = "\(error)" }
        }
        guard canAsk else { throw VitalsError("Removing the sudo rule on \(target.host) needs the password of \(login), and \(reason). Nothing was changed. Run herd remove machine \(target.host) in a terminal.") }
        say("\nsudo on \(target.host) asks for the password of \(login), to remove the rule there.")
        let status = try runner.run(Invocation(executable: "ssh", arguments: arguments("terminal"), timeout: 300, interactive: true)).status
        guard status == 0 else { throw VitalsError("Could not remove the sudo rule on \(target.host) (status \(status)). Nothing was changed here. Run herd remove machine \(target.host) to try again.") }
    }

    private static let script = #"""
    set -eu
    umask 077
    uid=$(/usr/bin/id -u)
    authorized="$HOME/.ssh/authorized_keys"
    rule="/etc/sudoers.d/herdofmacs-authrestart-$uid"
    [ ! -L "$authorized" ] || { echo 'Refusing symlinked authorized_keys' >&2; exit 1; }
    temporary=$(/usr/bin/mktemp -d "$HOME/.ssh/.herdofmacs-authrestart.XXXXXX")
    trap '/bin/rm -rf "$temporary"' 0
    trap 'exit 1' HUP INT TERM
    if [ -f "$authorized" ]; then
        /usr/bin/awk -v reboot="$1" -v login="$2" '
            { for (i = 1; i <= NF; i++) if ($i == reboot || $i == login) next; print }
        ' "$authorized" > "$temporary/authorized_keys"
    else : > "$temporary/authorized_keys"; fi
    # Every machine that reboots this account shares the rule. Some systems hide the folder from users.
    if [ -n "$1" ] && { [ -e "$rule" ] || [ ! -x "${rule%/*}" ]; } \
        && ! /usr/bin/grep -aq ' herdofmacs-authrestart$' "$temporary/authorized_keys"; then
        case "$3" in
            stdin) /usr/bin/sudo -S -p '' -v; exec </dev/null; set -- -n;;
            terminal) set --;;
            *) /usr/bin/sudo -n true 2>/dev/null || { echo herd:needs-password; exit 3; }; set -- -n;;
        esac
        /usr/bin/sudo "$@" /bin/rm -f "$rule"
    fi
    if [ -f "$authorized" ]; then
        /bin/chmod 600 "$temporary/authorized_keys"
        /bin/mv -f "$temporary/authorized_keys" "$authorized"
    fi
    """#
}
