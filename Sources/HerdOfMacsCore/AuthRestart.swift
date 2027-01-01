import Foundation
import CProcess

struct SecretInputProcess {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var executable = "/usr/bin/ssh"
    var timeout: Double = 60

    func send(arguments: [String], input: Data, home: URL) -> Int32 {
        let args = ([executable] + arguments).map { strdup($0) } + [nil]
        let env = ProcessRunner(environment: environment).environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { args.forEach { free($0) }; env.forEach { free($0) } }
        return input.withUnsafeBytes { bytes in
            mv_send(executable, args, env, home.path, bytes.bindMemory(to: UInt8.self).baseAddress, input.count, timeout)
        }
    }
}

struct AuthRestart {
    struct Target: Codable {
        var host: String
        var user: String
        var passwordSecret: String?
        var lastRestart: Date?

        func validate() throws {
            try AuthRestart.validateHost(host)
            try AuthRestart.validateUser(user)
            if let passwordSecret { try Settings.validateSecretReference(passwordSecret) }
        }
    }

    static let remoteCommand = "sudo -n /usr/bin/fdesetup authrestart -inputplist"
    let paths: Paths
    let settings: Settings
    var secrets: SecretCapturing = SecretProcess()
    var promptPassword: (String) throws -> String = promptRestartPassword
    var chooseMachine: ([Target]) throws -> String = { try promptForMachine($0) }
    var send: ([String], Data, URL) -> Int32 = SecretInputProcess().send

    var hostsFile: URL { paths.config.appendingPathComponent("authrestart-hosts.json") }
    var lockFile: URL { paths.config.appendingPathComponent("authrestart.lock") }
    var vaultPath: String { settings.authrestart?.dotsecenv_vault ?? paths.config.appendingPathComponent("vault").path }

    static func validatePassword(_ password: String) throws {
        guard !password.isEmpty, password.utf8.count <= 16 * 1024,
              password.unicodeScalars.allSatisfy({ scalar in
                  [9, 10, 13].contains(scalar.value) || (scalar.value >= 32 && scalar.value != 0xFFFE && scalar.value != 0xFFFF)
              }) else { throw VitalsError("The restart password is empty, too large or contains characters invalid in an XML plist") }
    }

    static func validateHost(_ host: String) throws {
        guard host.utf8.count <= 253,
              host.range(of: #"\A[A-Za-z0-9:][A-Za-z0-9.:-]*\z"#, options: .regularExpression) != nil else {
            throw VitalsError("Specify a hostname or IP address")
        }
    }

    static func validateUser(_ user: String) throws {
        guard user.utf8.count <= 255, user != "root",
              user.range(of: #"\A[A-Za-z_][A-Za-z0-9_.-]*\z"#, options: .regularExpression) != nil else {
            throw VitalsError("Specify a local FileVault account name")
        }
    }

    func keyFile(_ host: String) -> URL {
        paths.config.appendingPathComponent("authrestart-keys").appendingPathComponent(host).appendingPathComponent("id_ed25519")
    }

    /// Without the key, `herd` can log in to the machine but not reboot it.
    func hasKey(_ host: String) -> Bool { FileManager.default.fileExists(atPath: keyFile(host).path) }
    var vaultName: String {
        let path = credentialPath(vaultPath, home: paths.home), home = paths.home.path + "/"
        return path.hasPrefix(home) ? "~/" + path.dropFirst(home.count) : path
    }
    /// The names in the restart vault, without reading a value.
    func secretNames() throws -> Set<String> {
        let config = settings.authrestart
        return try HerdOfMacsCore.secretNames(home: paths.home, config: config?.dotsecenv_config, vault: vaultPath, gpgHome: config?.gpg_home, process: secrets)
    }

    func targets() throws -> [Target] {
        guard FileManager.default.fileExists(atPath: hostsFile.path) else { return [] }
        do {
            let targets = try JSONDecoder().decode([Target].self, from: Data(contentsOf: hostsFile))
            for target in targets { try target.validate() }
            guard Set(targets.map { $0.host.lowercased() }).count == targets.count else { throw VitalsError("Duplicate hosts") }
            return targets
        } catch { throw VitalsError("Invalid authrestart-hosts.json; refusing to overwrite saved hosts") }
    }

    func remember(_ target: Target) throws {
        try target.validate()
        var saved = try targets().filter { $0.host.lowercased() != target.host.lowercased() }
        saved.append(target)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try atomicWrite(String(decoding: encoder.encode(saved.sorted { $0.host < $1.host }), as: UTF8.self) + "\n", to: hostsFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: hostsFile.path)
    }

    /// Screen Sharing address for `herd connect machine`; a bare host uses its saved account.
    func screenSharingURL(_ destination: String) throws -> String {
        let parts = destination.split(separator: "@", omittingEmptySubsequences: false).map(String.init)
        guard parts.count <= 2 else { throw VitalsError("Usage: herd connect machine [user@]host") }
        let host = parts[parts.count - 1]
        try Self.validateHost(host)
        let user = parts.count == 2 ? parts[0] : try targets().first { $0.host.lowercased() == host.lowercased() }?.user
        if let user { try Self.validateUser(user) }
        // One colon separates a port; an IPv6 address has more and needs brackets.
        let address = host.filter { $0 == ":" }.count > 1 ? "[\(host)]" : host
        return "vnc://" + (user.map { $0 + "@" } ?? "") + address
    }

    func run(host: String? = nil, passwordSecret: String? = nil, dryRun: Bool = false) throws -> String {
        let host = try host ?? chooseMachine(targets())
        try Self.validateHost(host)
        if let passwordSecret { try Settings.validateSecretReference(passwordSecret) }
        let lock = dryRun ? nil : try JobLock(lockFile)
        defer { withExtendedLifetime(lock) {} }
        guard var target = try targets().first(where: { $0.host.lowercased() == host.lowercased() }) else {
            throw VitalsError("Machine is not configured. Run herd add machine user@host --rebootable.")
        }
        let config = settings.authrestart
        let reference = passwordSecret ?? target.passwordSecret
        if dryRun {
            return "[dry-run] Request one authenticated restart of \(target.user)@\(target.host) using its restricted key. No credentials read or connection opened."
                + (reference.map { "\nPassword reference: \($0)" } ?? "")
        }
        let password: String
        if let reference {
            password = try readSecret(reference, home: paths.home, config: config?.dotsecenv_config,
                                      vault: vaultPath,
                                      gpgHome: config?.gpg_home, process: secrets)
        } else {
            password = try promptPassword("\(target.user)@\(target.host)")
        }
        try Self.validatePassword(password)
        var input = try PropertyListSerialization.data(fromPropertyList: ["Username": target.user, "Password": password], format: .xml, options: 0)
        defer { input.resetBytes(in: input.startIndex..<input.endIndex) }
        // IdentityFile=none prevents fallback to default keys when the -i file is missing.
        let arguments = ["-F", "/dev/null", "-T", "-S", "none",
                         "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "IdentityFile=none",
                         "-o", "PreferredAuthentications=publickey", "-o", "StrictHostKeyChecking=yes",
                         "-o", "UpdateHostKeys=no", "-o", "ConnectTimeout=10", "-o", "ConnectionAttempts=1",
                         "-i", keyFile(target.host).path, "-l", target.user,
                         "--", target.host, Self.remoteCommand]
        let status = send(arguments, input, paths.home)
        guard status == 0 else {
            throw VitalsError("Authenticated restart not confirmed (SSH status \(status)). Check the Mac before retrying; a disconnect can occur after the restart starts. Child output was discarded to protect the password.")
        }
        target.lastRestart = Date()
        do { try remember(target) }
        catch { throw VitalsError("Restart request accepted, but host history could not be saved. Check the Mac before retrying.") }
        return "\n" + terminalColor("Restart request accepted", 32) + "\n  Host:  \(target.host)"
            + "\n\nBoot and job recovery have not been verified.\n"
    }
}

private func promptRestartPassword(_ destination: String) throws -> String {
    // A terminal on stdin is not always one that /dev/tty can open.
    let refusal = promptRefusal(), terminal = refusal == nil ? open("/dev/tty", O_RDWR | O_CLOEXEC) : -1
    guard terminal >= 0 else {
        throw VitalsError((refusal ?? "Cannot open the terminal") + ", and a terminal is required for the FileVault password. Configure --password-secret for unattended restarts.")
    }
    defer { close(terminal) }
    return try readTerminalPassword("\n" + terminalColor("FileVault password", 36, fd: terminal)
        + "\n  Account:  \(destination)\n\n" + terminalColor("Password: ", 36, fd: terminal), from: terminal)
}

/// Asks which configured Mac to reboot. Enter alone cancels.
func promptForMachine(_ targets: [AuthRestart.Target], input: Int32 = STDIN_FILENO) throws -> String {
    let targets = targets.sorted { $0.host < $1.host }
    guard !targets.isEmpty else { throw VitalsError("No machines are configured. Run herd add machine user@host --rebootable.") }
    if let refusal = promptRefusal(input: input) {
        throw VitalsError("\(refusal). Name the machine. Configured: " + targets.map(\.host).joined(separator: ", "))
    }
    let notes = targets.map { $0.lastRestart.map { "  (last request accepted \(stamp($0)))" } ?? "" }
    return targets[try promptForChoice(targets.map(\.host), notes: notes, question: "Reboot which machine?", input: input)].host
}

func readTerminalPassword(_ prompt: String, from terminal: Int32) throws -> String {
    var buffer = [UInt8](repeating: 0, count: 16 * 1024)
    defer { _ = buffer.withUnsafeMutableBytes { $0.initializeMemory(as: UInt8.self, repeating: 0) } }
    var count = 0
    let status = mv_read_password(terminal, prompt, &buffer, buffer.count, &count)
    guard status == 0, mv_cancelled() == 0 else { throw VitalsError("Password input failed or was cancelled; no remote command was sent") }
    guard let password = String(bytes: buffer.prefix(count), encoding: .utf8) else {
        throw VitalsError("FileVault password must be valid UTF-8")
    }
    return password
}
