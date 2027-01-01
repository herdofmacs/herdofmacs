import Foundation

/// `herd add machine`: a login for sessions, and a key that can only reboot the machine.
struct AuthRestartSetup {
    struct Options {
        var allowsRebooting = true
        /// Read the FileVault password and store it, or use this secret.
        var readsPassword = false, reference: String?
        var dryRun = false
    }
    /// How `sudo` on the target gets its password.
    private enum Authentication: String { case stdin, terminal, none }
    private struct Probe { let kind: AuthRestart.Reboot, sudoIsFree: Bool, isLinux: Bool }

    let paths: Paths
    let settings: Settings
    let runner: Running
    var secrets: SecretCapturing = SecretProcess()
    var readPassword: (_ note: String) throws -> String? = { try readSetupPassword(note: $0) }
    var send: ([String], Data, URL) -> Int32 = SecretInputProcess(timeout: 300).send
    var ask: (String) throws -> String = { try promptForLine($0) }
    var choose: ([String], [String], String) throws -> Int = { try promptForChoice($0, notes: $1, question: $2) }
    var say: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }
    /// Keeps the login for `--machine` and the session pickers.
    var remember: (String) -> Void = { _ in }

    private var restart: AuthRestart { AuthRestart(paths: paths, settings: settings, secrets: secrets) }
    private var ssh: SSHLogin { SSHLogin(runner: runner, home: paths.home) }

    private static func target(_ destination: String) throws -> AuthRestart.Target {
        let parts = destination.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw VitalsError("Name the machine as user@host, such as admin@macmini.local") }
        let target = AuthRestart.Target(host: String(parts[1]).lowercased(), user: String(parts[0]), sessionsOnly: true)
        try target.validate()
        return target
    }

    // MARK: Without questions

    func run(destination: String, options: Options = Options()) throws -> String {
        var target = try Self.target(destination)
        let login = "\(target.user)@\(target.host)"
        if let reference = options.reference { try Settings.validateSecretReference(reference) }
        if options.dryRun { return try plan(target, options) }
        let lock = try JobLock(restart.lockFile)
        defer { withExtendedLifetime(lock) {} }
        if let problem = try ssh.problem(login) {
            throw VitalsError(problem.text(login) + ". Nothing was changed." + (problem == .refused || problem == .unknownHostKey ? " To set the login up, run herd add machine --interactive in a terminal." : ""))
        }
        target = try save(target)
        guard options.allowsRebooting else { return try report(target) }
        let probe = try probe(login)
        try ssh.checkName(user: target.user, host: target.host)
        var password: String?
        if let reference = options.reference {
            password = try restart.secret(reference)
            if probe.kind == .filevault { target.passwordSecret = reference }
        } else if options.readsPassword {
            password = try readPassword(probe.kind == .filevault ? storageNote(try Self.reference(for: target.host)) : "Used once for sudo on \(target.host), and not stored: it does not use FileVault.")
            guard password != nil else { throw VitalsError("No password was given. \(login) is saved for sessions, without rebooting.") }
        } else if !probe.sudoIsFree, let stored = target.passwordSecret { password = try restart.secret(stored) }
        guard password != nil || probe.sudoIsFree else {
            throw VitalsError("\(login) is saved for sessions, but it cannot be rebooted yet: sudo there needs a password. Add --filevault-password, or run herd add machine --interactive in a terminal. To leave rebooting out, add --disallow-rebooting.")
        }
        if options.readsPassword, probe.kind == .filevault, let password { target.passwordSecret = try store(password, for: target.host) }
        return try report(install(target, probe.kind, password == nil ? .none : .stdin, password))
    }

    private func plan(_ target: AuthRestart.Target, _ options: Options) throws -> String {
        let login = "\(target.user)@\(target.host)"
        var steps = ["Check that an SSH key of this machine logs in as \(login), and save the login for sessions"]
        if options.allowsRebooting {
            steps.append("Create \(restart.newKeyFile(target.host).path), which can only reboot \(target.host), or reuse it")
            steps.append("Add that key and one sudo rule on \(target.host)")
            if options.readsPassword { steps.append("If it uses FileVault, store its password in \(restart.vaultName) as \(try Self.reference(for: target.host))") }
            if let reference = options.reference { steps.append("If it uses FileVault, take its password from \(restart.vaultName), \(reference)") }
        }
        return steps.map { "[dry-run] " + $0 }.joined(separator: "\n") + "\nNo credentials were read and no connection was opened."
    }

    // MARK: With questions

    func guide() throws -> String {
        say("This lets this machine log in to another one, and reboot it. Enter alone cancels a question.\n")
        var target = try Self.target(ask("Which machine? user@host: "))
        let login = "\(target.user)@\(target.host)"
        let lock = try JobLock(restart.lockFile)
        defer { withExtendedLifetime(lock) {} }
        var problem = try ssh.problem(login)
        if problem == .unknownHostKey {
            try ssh.askToTrust(login)
            problem = try ssh.problem(login)
        }
        if problem == .refused {
            let key = try chooseKey(login)
            say("\nInstalling the key. SSH asks for the password of \(login) once.")
            try ssh.install(key, on: login)
            target.installedKey = "\(key.type) \(key.blob)"
            problem = try ssh.problem(login)
        }
        if let problem { throw VitalsError(problem.text(login) + (target.installedKey == nil ? ". Nothing was changed." : ". The key was installed there, but the login does not work.")) }
        target = try save(target)
        say("\nLogin: \(login) works, and sessions can use it.")

        let probe: Probe
        do { probe = try self.probe(login); try ssh.checkName(user: target.user, host: target.host) } catch {
            say("\nRebooting: \(error)")
            return try report(target)
        }
        let past = probe.kind == .filevault
        say("""

            Rebooting: a new key in ~/.ssh, without a passphrase, can only reboot \(target.host). It opens no shell.
            One sudo rule there allows that single command.\(past ? " The machine uses FileVault, so a reboot continues to the login\nwindow and does not stop at the locked disk." : probe.isLinux ? " If its disk is encrypted, it stops there until someone\nunlocks it." : "")
            """)
        guard try choose(["Yes", "No"], [], "Let this machine reboot \(target.host)?") == 0 else { return try report(target) }
        var stores = false
        if past {
            let reference = try? Self.reference(for: target.host), known = target.passwordSecret ?? reference
            let kept = known.flatMap { name in (try? restart.secretNames())?.contains(name) == true ? name : nil }
            say("\nFileVault needs the password of \(login) for each reboot.")
            if let reference { say(storageNote(reference)) }
            var answers = [(name: String, act: () -> Void)]()
            if let kept { answers.append(("Use the stored one, \(kept)", { target.passwordSecret = kept })) }
            if reference != nil { answers.append(("Store it", { stores = true })) }
            answers.append(("Ask me at each reboot", { target.passwordSecret = nil }))
            answers[try choose(answers.map(\.name), [], "Where should it come from?")].act()
        }
        say("""

            Here:   \(restart.newKeyFile(target.host).path)\(stores ? "\n        the password, in " + restart.vaultName : "")
            There:  one line in ~/.ssh/authorized_keys
                    one rule in /etc/sudoers.d
            """)
        guard try choose(["Yes", "No"], [], "Make these changes?") == 0 else { return try report(target) }
        var password: String?
        if stores {
            password = try readPassword(storageNote(try Self.reference(for: target.host)))
            guard let password else { throw VitalsError("No password was given. \(login) is saved for sessions, without rebooting.") }
            target.passwordSecret = try store(password, for: target.host)
        } else if !probe.sudoIsFree { say("\nsudo on \(target.host) asks for the password now.") }
        return try report(install(target, probe.kind, password != nil ? .stdin : probe.sudoIsFree ? .none : .terminal, password))
    }

    private func chooseKey(_ login: String) throws -> SSHLogin.Key {
        // A reboot key must never become a login.
        let own = Set(try restart.targets().compactMap { SSHLogin.Key(readText(URL(fileURLWithPath: restart.keyFile($0.host).path + ".pub")), source: "")?.blob })
        let keys = try ssh.keys(except: own), usable = keys.filter { $0.unlock == nil }, locked = keys.filter { $0.unlock != nil }
        let hint = locked.map { "  \($0.source) has a passphrase. To use it, run: \($0.unlock!)" }.joined(separator: "\n")
        guard !usable.isEmpty else {
            throw VitalsError("No SSH key on this machine can log in without a passphrase. Nothing was changed.\n" + (hint.isEmpty ? "  Create one: ssh-keygen -t ed25519" : hint))
        }
        say("\nLogin: \(login) accepts none of this machine's keys yet. The one you choose can then open a shell there.")
        if !hint.isEmpty { say(hint) }
        return usable[try choose(usable.map(\.label), usable.map { "  (\($0.source))" }, "Which key?")]
    }

    // MARK: Parts

    private func storageNote(_ reference: String) -> String {
        "A stored password stays on this machine, encrypted with your GPG key: \(restart.vaultName), \(reference)."
    }
    /// Keeps what an earlier run saved for the same account.
    private func save(_ new: AuthRestart.Target) throws -> AuthRestart.Target {
        var target = new
        if let existing = try restart.targets().first(where: { $0.host.lowercased() == new.host }), existing.user == new.user {
            target = existing
            target.installedKey = new.installedKey ?? existing.installedKey
        }
        try restart.remember(target)
        remember("\(target.user)@\(target.host)")
        return target
    }
    private func probe(_ login: String) throws -> Probe {
        let script = #"/bin/sh -c 'printf "herd:%s:%s:%s\n" "$(uname -s)" "$(/usr/bin/fdesetup isactive 2>/dev/null)" "$(sudo -n true 2>/dev/null && echo free)"'"#
        let result = try runner.run(Invocation(executable: "ssh", arguments: RemoteSessions.options + ["--", login, script], timeout: 30))
        // The prefix skips anything the login shell's profile prints.
        guard let fields = result.output.components(separatedBy: "\n").last(where: { $0.hasPrefix("herd:") })?.components(separatedBy: ":"), fields.count == 4 else {
            throw VitalsError("Cannot tell which system \(login) runs. It is saved for sessions.")
        }
        guard ["Darwin", "Linux"].contains(fields[1]) else { throw VitalsError("herd reboots only Macs and Linux machines, and \(login) runs \(fields[1]). It is saved for sessions.") }
        return Probe(kind: fields[2] == "true" ? .filevault : .plain, sudoIsFree: fields[3] == "free", isLinux: fields[1] == "Linux")
    }
    private func store(_ password: String, for host: String) throws -> String {
        let reference = try Self.reference(for: host), config = settings.authrestart
        try writeSecret(reference, password: password, home: paths.home, config: config?.dotsecenv_config, vault: restart.vaultPath, gpgHome: config?.gpg_home)
        return reference
    }
    /// The key pair without a passphrase. One in the folder of earlier versions moves to ~/.ssh.
    private func rebootKey(_ host: String) throws -> String {
        let fm = FileManager.default, key = restart.newKeyFile(host), old = restart.keyFile(host), folder = key.deletingLastPathComponent()
        func publicFile(_ key: URL) -> URL { URL(fileURLWithPath: key.path + ".pub") }
        for path in [key, publicFile(key), old, publicFile(old)] { try rejectSymlink(path) }
        let found = [old, publicFile(old)].filter { fm.fileExists(atPath: $0.path) }
        guard found.count != 1 else { throw VitalsError("Incomplete reboot key pair: only \(found[0].path) exists. Restore the other file or delete this one, then try again.") }
        if !fm.fileExists(atPath: folder.path) { try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
        if found.isEmpty {
            _ = try runner.output("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key.path, "-C", "herdofmacs-authrestart"])
        } else if old != key {
            try fm.copyItem(at: publicFile(old), to: publicFile(key))
            try fm.moveItem(at: old, to: key)
            try? fm.removeItem(at: old.deletingLastPathComponent())
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let fields = try String(contentsOf: publicFile(key), encoding: .utf8).split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, fields[0] == "ssh-ed25519" else { throw VitalsError("The reboot key must be Ed25519") }
        try validateRestartPublicKey(String(fields[1]))
        return String(fields[1])
    }
    private func install(_ saved: AuthRestart.Target, _ kind: AuthRestart.Reboot, _ authentication: Authentication, _ password: String?) throws -> AuthRestart.Target {
        var target = saved
        let login = "\(target.user)@\(target.host)", blob = try rebootKey(target.host)
        // Only the fixed script and the validated public key enter the remote shell command.
        let arguments = Self.sshArguments(login, Self.remoteCommand(Self.installScript, [blob, authentication.rawValue, kind.rawValue]), terminal: authentication == .terminal)
        let problem: String?
        if let password, authentication == .stdin {
            var input = Data((password + "\n").utf8)
            defer { input.resetBytes(in: input.startIndex..<input.endIndex) }
            let status = send(arguments, input, paths.home)
            problem = status == 0 ? nil : "status \(status). Is the password right, and may \(target.user) use sudo?"
        } else {
            let result = try runner.run(Invocation(executable: "ssh", arguments: arguments, timeout: 300, interactive: authentication == .terminal))
            problem = result.succeeded ? nil : "status \(result.status)" + (result.output.isEmpty ? "" : ": \(result.output.suffix(500))")
        }
        if let problem { throw VitalsError("\(login) is saved for sessions, but rebooting could not be set up: \(problem)") }
        target.sessionsOnly = nil; target.reboot = kind
        if kind == .plain { target.passwordSecret = nil }
        try restart.remember(target)
        return target
    }
    private func report(_ target: AuthRestart.Target) throws -> String {
        "\n" + terminalColor("Machine added", 32) + "\n\n" + SavedMachines(restart: restart, answered: [target.host]).describe(target) + "\n\n"
            + terminalColor("Use it", 36) + "\n  herd new session --machine \(target.host) --agent claude" + (target.canReboot ? "\n  herd reboot machine \(target.host)" : "") + "\n"
    }

    /// The same host always gets the same name, so nobody has to remember one.
    static func reference(for host: String) throws -> String {
        let hostname = host.hasSuffix(".") ? String(host.dropLast()) : host
        let isAddress = hostname.contains(":") || hostname.allSatisfy { $0.isNumber || $0 == "." }
        let name = isAddress ? "IP_" + hostname.uppercased().replacingOccurrences(of: "[.:]", with: "_", options: .regularExpression)
            : hostname.uppercased().replacingOccurrences(of: "-", with: "_")
        let reference = "authrestart::" + name
        let invalid = VitalsError("herd cannot make a vault name from \(host). Store the password in the vault yourself, and pass its name with --filevault-password-ref.")
        guard !name.contains("___"), !name.contains(".."), !name.hasSuffix("_"), !name.hasSuffix(".") else { throw invalid }
        do { try Settings.validateSecretReference(reference) } catch { throw invalid }
        return reference
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Runs a fixed script under the setup lock. The words are validated keys and names, or empty.
    static func remoteCommand(_ script: String, _ words: [String]) -> String {
        let prepare = #"""
        set -eu
        umask 077
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
        ssh="$HOME/.ssh"
        [ ! -L "$ssh" ] || { echo 'Refusing a symlinked .ssh directory' >&2; exit 1; }
        /bin/mkdir -p "$ssh"
        [ ! -L "$ssh/herdofmacs-authrestart.lock" ] || { echo 'Refusing a symlinked setup lock' >&2; exit 1; }
        locked() {
            if [ -x /usr/bin/lockf ]; then exec /usr/bin/lockf -k -t 0 "$@"; else exec /usr/bin/flock -n "$@"; fi
        }
        locked "$ssh/herdofmacs-authrestart.lock" /bin/sh -c
        """#
        let command = prepare + " " + quote(script) + #" herdofmacs-authrestart "$@""#
        return "/bin/sh -c " + quote(command) + " herdofmacs-authrestart " + words.map { $0.isEmpty ? "''" : $0 }.joined(separator: " ")
    }
    static func sshArguments(_ login: String, _ command: String, terminal: Bool) -> [String] {
        ["-S", "none", terminal ? "-t" : "-T"] + RemoteSessions.options + ["--", login, command]
    }

    // Stock macOS tools let setup run without a herd binary on the target.
    private static let installScript = #"""
    set -eu
    umask 077
    # Apple's install copies safely only with -S. GNU's always does, and reads -S as a backup suffix.
    case "$(/usr/bin/uname -s)" in
        Darwin) options='-S -g wheel';;
        Linux) options='-g root';;
        *) echo 'The target must run macOS or Linux' >&2; exit 1;;
    esac
    user=$(/usr/bin/id -un)
    uid=$(/usr/bin/id -u)
    case "$user" in
      ''|root|[!A-Za-z_]*|*[!A-Za-z0-9_.-]*) echo 'Invalid FileVault account name' >&2; exit 1;;
    esac
    [ "${#user}" -le 255 ] || exit 1
    case "$uid" in ''|*[!0-9]*) exit 1;; esac
    ssh="$HOME/.ssh"
    authorized="$ssh/authorized_keys"
    [ ! -L "$authorized" ] || { echo 'Refusing symlinked authorized_keys' >&2; exit 1; }
    if [ -e "$authorized" ] && [ ! -f "$authorized" ]; then
        echo 'authorized_keys must be a regular file' >&2; exit 1
    fi
    filevault='restrict,command="\#(AuthRestart.remoteCommand)" ssh-ed25519 '"$1"' herdofmacs-authrestart'
    # Any login with this key runs its command, so a plain reboot also needs the word.
    plain="restrict,command=\"/bin/sh -c 'case \$SSH_ORIGINAL_COMMAND in \#(AuthRestart.plainCommand)) exec sudo -n /sbin/shutdown -r now;; esac'\" ssh-ed25519 $1 herdofmacs-authrestart"
    if [ "$3" = filevault ]; then line=$filevault other=$plain; else line=$plain other=$filevault; fi
    temporary=$(/usr/bin/mktemp -d "$ssh/.herdofmacs-authrestart.XXXXXX")
    trap '/bin/rm -rf "$temporary"' 0
    trap 'exit 1' HUP INT TERM
    # Drop this key's line for the other kind of reboot, and the one from before the rename from macvitals.
    if [ -f "$authorized" ]; then
        /usr/bin/grep -aFvx -e "$other" -e "${filevault% *} macvitals-authrestart" "$authorized" > "$temporary/authorized_keys" || [ $? -eq 1 ]
    else : > "$temporary/authorized_keys"; fi
    /bin/chmod 600 "$temporary/authorized_keys"
    /usr/bin/awk -v key="$1" -v expected="$line" '
        { for (i = 1; i <= NF; i++) if ($i == key && $0 != expected) exit 1 }
    ' "$temporary/authorized_keys" || {
        echo 'This key already has different SSH permissions; use the dedicated restart key' >&2; exit 1
    }
    if [ "$3" = filevault ]; then
        for check in isactive supportsauthrestart; do
            supported=$(/usr/bin/fdesetup "$check")
            [ "$supported" = true ] || {
                echo 'The target must have FileVault enabled and support authenticated restarts' >&2; exit 1
            }
        done
        rule='NOLOG_INPUT: NOLOG_OUTPUT: /usr/bin/fdesetup authrestart -inputplist'
    else rule='/sbin/shutdown -r now'; fi
    printf '%s ALL=(root) NOPASSWD: %s\n' "$user" "$rule" > "$temporary/sudoers"
    if [ "$2" = stdin ]; then
        /usr/bin/sudo -S -p '' -v
        exec </dev/null
        set -- -n
    elif [ "$2" = none ]; then
        set -- -n
    else
        set --
    fi
    /usr/bin/sudo "$@" /usr/sbin/visudo -cf "$temporary/sudoers"
    /usr/bin/sudo "$@" /usr/bin/install $options -m 0440 -o root "$temporary/sudoers" "/etc/sudoers.d/herdofmacs-authrestart-$uid"
    /usr/bin/sudo "$@" /bin/rm -f "/etc/sudoers.d/macvitals-authrestart-$uid"
    /usr/bin/sudo "$@" /usr/sbin/visudo -c
    if ! /usr/bin/grep -Fqx -e "$line" "$temporary/authorized_keys"; then
        if [ -s "$temporary/authorized_keys" ] && [ -n "$(/usr/bin/tail -c 1 "$temporary/authorized_keys")" ]; then
            printf '\n' >> "$temporary/authorized_keys"
        fi
        printf '%s\n' "$line" >> "$temporary/authorized_keys"
        /bin/mv -f "$temporary/authorized_keys" "$authorized"
    fi
    /bin/chmod 700 "$ssh"
    /bin/chmod 600 "$authorized"
    printf 'Installed restart-only SSH key for %s; normal login keys are preserved.\n' "$user"
    """#
}

func readSetupPassword(note: String = "", input: Int32 = STDIN_FILENO) throws -> String? {
    if isatty(input) == 1 {
        if let refusal = promptRefusal(input: input) { throw VitalsError("\(refusal). Pipe the account password into this command, such as with herd add machine user@host --filevault-password <file.") }
        guard let path = ttyname(input) else { throw VitalsError("Cannot find the setup terminal") }
        let terminal = open(path, O_RDWR | O_CLOEXEC | O_NOCTTY)
        guard terminal >= 0 else { throw VitalsError("Cannot open the setup terminal for password input") }
        defer { close(terminal) }
        let prompt = "\n" + terminalColor("Account password", 36, fd: terminal)
            + "\n" + note + "\nPress Enter to cancel.\n\n"
            + terminalColor("Password: ", 36, fd: terminal)
        let password = try readTerminalPassword(prompt, from: terminal)
        guard !password.isEmpty else { return nil }
        try validateSetupPassword(password)
        return password
    }
    let handle = FileHandle(fileDescriptor: input, closeOnDealloc: false)
    var data = Data()
    defer { data.resetBytes(in: data.startIndex..<data.endIndex) }
    while data.count < 16 * 1024 + 2 {
        guard let chunk = try handle.read(upToCount: 16 * 1024 + 2 - data.count), !chunk.isEmpty else { break }
        data.append(chunk)
    }
    guard !data.isEmpty else { return nil }
    if data.last == 10 { data.removeLast() }
    guard let password = String(data: data, encoding: .utf8) else { throw VitalsError("FileVault password must be valid UTF-8") }
    try validateSetupPassword(password)
    return password
}

private func validateSetupPassword(_ password: String) throws {
    try AuthRestart.validatePassword(password)
    // sudo -S stops at CR/LF and accepts at most 1,023 password bytes.
    guard password.utf8.count <= 1023, !password.utf8.contains(10), !password.utf8.contains(13) else {
        throw VitalsError("Setup requires an account password of at most 1,023 UTF-8 bytes without CR or LF for sudo")
    }
}

private func rejectSymlink(_ file: URL) throws {
    guard (try? FileManager.default.destinationOfSymbolicLink(atPath: file.path)) == nil else {
        throw VitalsError("Refusing to replace a symlink during restart setup: \(file.path)")
    }
}

private func validateRestartPublicKey(_ blob: String) throws {
    let prefix = Data([0, 0, 0, 11] + Array("ssh-ed25519".utf8) + [0, 0, 0, 32])
    guard let bytes = Data(base64Encoded: blob), bytes.count == 51,
          bytes.starts(with: prefix), bytes.base64EncodedString() == blob else {
        throw VitalsError("Invalid Ed25519 public key")
    }
}
