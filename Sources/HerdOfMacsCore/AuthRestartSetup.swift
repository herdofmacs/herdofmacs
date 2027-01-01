import Foundation

struct AuthRestartSetup {
    let paths: Paths
    let settings: Settings
    let runner: Running
    var readPassword: () throws -> String? = { try readSetupPassword() }
    var send: ([String], Data, URL) -> Int32 = SecretInputProcess(timeout: 300).send

    func run(destination: String, passwordSecret: String? = nil, useHostSecret: Bool = false, dryRun: Bool = false) throws -> String {
        let parts = destination.split(separator: "@", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw VitalsError("Setup requires user@host") }
        let host = String(parts[1]).lowercased(), user = String(parts[0])
        var target = AuthRestart.Target(host: host, user: user, passwordSecret: passwordSecret)
        try target.validate()
        if useHostSecret { target.passwordSecret = try Self.hostSecretReference(host) }
        let referenceDescription = target.passwordSecret.map { "\nPassword reference: \($0)" } ?? ""
        if dryRun { return "[dry-run] Create or reuse a restricted restart key, deploy its public key over SSH to \(user)@\(host), and install the exact sudoers rule." + referenceDescription }

        let restart = AuthRestart(paths: paths, settings: settings)
        let lock = try JobLock(restart.lockFile)
        defer { withExtendedLifetime(lock) {} }
        let existing = try restart.targets().first { $0.host == host }
        target.lastRestart = existing?.lastRestart
        let password = try readPassword()
        if password != nil, target.passwordSecret == nil { target.passwordSecret = try Self.hostSecretReference(host) }
        target.passwordSecret = target.passwordSecret ?? (existing?.user == user ? existing?.passwordSecret : nil)
        let key = restart.keyFile(host), publicKey = URL(fileURLWithPath: restart.keyFile(host).path + ".pub")
        let fm = FileManager.default
        for path in [key.deletingLastPathComponent().deletingLastPathComponent(), key.deletingLastPathComponent(), key, publicKey] {
            try rejectSymlink(path)
        }
        let privateExists = fm.fileExists(atPath: key.path), publicExists = fm.fileExists(atPath: publicKey.path)
        guard privateExists == publicExists else { throw VitalsError("Incomplete restart key pair; restore its missing file before retrying setup") }
        if !privateExists {
            try fm.createDirectory(at: key.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = try runner.output("/usr/bin/ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-f", key.path, "-C", "herdofmacs-authrestart"])
        }
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let fields = try String(contentsOf: publicKey, encoding: .utf8).split(whereSeparator: \.isWhitespace)
        guard fields.count >= 2, fields[0] == "ssh-ed25519" else { throw VitalsError("The restart public key must be Ed25519") }
        let blob = String(fields[1])
        try validateRestartPublicKey(blob)
        if password != nil {
            // The password run is non-interactive, so ask about an unknown host key here first.
            let trust = Invocation(executable: "/usr/bin/ssh", arguments: [
                "-F", "/dev/null", "-S", "none", "-T", "-o", "IdentitiesOnly=yes", "-o", "PreferredAuthentications=publickey",
                "-o", "StrictHostKeyChecking=ask", "--", "\(user)@\(host)", "true"], timeout: 300, interactive: true)
            guard try runner.run(trust).succeeded else {
                throw VitalsError("Cannot reach \(user)@\(host) with a trusted host key and your SSH login key; nothing was stored.")
            }
        }
        if let password, let reference = target.passwordSecret {
            let config = settings.authrestart
            try writeSecret(reference, password: password, home: paths.home, config: config?.dotsecenv_config,
                            vault: restart.vaultPath, gpgHome: config?.gpg_home)
        }
        var arguments = ["-F", "/dev/null", "-S", "none", "-o", "IdentitiesOnly=yes"]
        if password != nil { arguments += ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes"] }
        else { arguments += ["-t", "-o", "StrictHostKeyChecking=ask"] }
        // Only the fixed script and validated public key enter the remote shell command.
        arguments += ["--", "\(user)@\(host)", Self.remoteCommand(blob, passwordProvided: password != nil)]
        let succeeded: Bool
        if let password {
            var input = Data((password + "\n").utf8)
            defer { input.resetBytes(in: input.startIndex..<input.endIndex) }
            succeeded = send(arguments, input, paths.home) == 0
        } else {
            succeeded = try runner.run(Invocation(executable: "/usr/bin/ssh", arguments: arguments,
                                                   timeout: 300, interactive: true)).succeeded
        }
        guard succeeded else { throw VitalsError("SSH setup failed; the host was not saved. Password reuse requires working SSH key access, a trusted host key and sudo credential caching. The target must support FileVault authenticated restarts.") }
        try restart.remember(target)
        return "\n" + terminalColor("Restart access configured", 32)
            + "\n  Host:    \(host)"
            + (target.passwordSecret.map { "\n  Secret:  \($0)" } ?? "")
            + "\n\n" + terminalColor("Reboot command", 36) + "\n  herd reboot machine \(host)\n"
    }

    private static func hostSecretReference(_ host: String) throws -> String {
        let hostname = host.hasSuffix(".") ? String(host.dropLast()) : host
        let name = hostname.uppercased().replacingOccurrences(of: "-", with: "_")
        let reference = "authrestart::" + name
        let invalid = VitalsError("Cannot derive a dotsecenv key for this host. Pass --password-secret reference explicitly.")
        guard !name.contains("___"), !name.contains(".."), !name.hasSuffix("_"), !name.hasSuffix(".") else { throw invalid }
        do { try Settings.validateSecretReference(reference) }
        catch { throw invalid }
        return reference
    }

    private static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func remoteCommand(_ blob: String, passwordProvided: Bool) -> String {
        let prepare = #"""
        set -eu
        umask 077
        export PATH=/usr/bin:/bin:/usr/sbin:/sbin LC_ALL=C
        [ "$(/usr/bin/uname -s)" = Darwin ] || { echo 'The target must run macOS' >&2; exit 1; }
        ssh="$HOME/.ssh"
        [ ! -L "$ssh" ] || { echo 'Refusing a symlinked .ssh directory' >&2; exit 1; }
        /bin/mkdir -p "$ssh"
        [ ! -L "$ssh/herdofmacs-authrestart.lock" ] || { echo 'Refusing a symlinked setup lock' >&2; exit 1; }
        exec /usr/bin/lockf -k -t 0 "$ssh/herdofmacs-authrestart.lock" /bin/sh -c
        """#
        let command = prepare + " " + quote(installScript) + #" herdofmacs-authrestart "$1" "# + (passwordProvided ? "stdin" : "terminal")
        return "/bin/sh -c " + quote(command) + " herdofmacs-authrestart " + blob
    }

    // Stock macOS tools let setup run without a herd binary on the target.
    private static let installScript = #"""
    set -eu
    umask 077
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
    line='restrict,command="\#(AuthRestart.remoteCommand)" ssh-ed25519 '"$1"' herdofmacs-authrestart'
    temporary=$(/usr/bin/mktemp -d "$ssh/.herdofmacs-authrestart.XXXXXX")
    trap '/bin/rm -rf "$temporary"' 0
    trap 'exit 1' HUP INT TERM
    # Drop the line written before the rename from macvitals; the new one replaces it.
    if [ -f "$authorized" ]; then
        /usr/bin/grep -aFvx "${line% *} macvitals-authrestart" "$authorized" > "$temporary/authorized_keys" || [ $? -eq 1 ]
    else : > "$temporary/authorized_keys"; fi
    /bin/chmod 600 "$temporary/authorized_keys"
    /usr/bin/awk -v key="$1" -v expected="$line" '
        { for (i = 1; i <= NF; i++) if ($i == key && $0 != expected) exit 1 }
    ' "$temporary/authorized_keys" || {
        echo 'This key already has different SSH permissions; use the dedicated restart key' >&2; exit 1
    }
    for check in isactive supportsauthrestart; do
        supported=$(/usr/bin/fdesetup "$check")
        [ "$supported" = true ] || {
            echo 'The target must have FileVault enabled and support authenticated restarts' >&2; exit 1
        }
    done
    printf '%s ALL=(root) NOPASSWD: NOLOG_INPUT: NOLOG_OUTPUT: /usr/bin/fdesetup authrestart -inputplist\n' "$user" > "$temporary/sudoers"
    if [ "$2" = stdin ]; then
        /usr/bin/sudo -S -p '' -v
        exec </dev/null
        set -- -n
    else
        set --
    fi
    /usr/bin/sudo "$@" /usr/sbin/visudo -cf "$temporary/sudoers"
    /usr/bin/sudo "$@" /usr/bin/install -S -m 0440 -o root -g wheel "$temporary/sudoers" "/etc/sudoers.d/herdofmacs-authrestart-$uid"
    /usr/bin/sudo "$@" /bin/rm -f "/etc/sudoers.d/macvitals-authrestart-$uid"
    /usr/bin/sudo "$@" /usr/sbin/visudo -c
    if ! /usr/bin/grep -Fqx "$line" "$temporary/authorized_keys"; then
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

func readSetupPassword(input: Int32 = STDIN_FILENO) throws -> String? {
    if isatty(input) == 1 {
        if let refusal = promptRefusal(input: input) { throw VitalsError("\(refusal). Pipe the account password into this command, or use </dev/null to store none.") }
        guard let path = ttyname(input) else { throw VitalsError("Cannot find the setup terminal") }
        let terminal = open(path, O_RDWR | O_CLOEXEC | O_NOCTTY)
        guard terminal >= 0 else { throw VitalsError("Cannot open the setup terminal for password input") }
        defer { close(terminal) }
        let prompt = "\n" + terminalColor("Account password", 36, fd: terminal)
            + "\nSaved in the vault for sudo and FileVault restarts.\nPress Enter to skip saving a password.\n\n"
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
