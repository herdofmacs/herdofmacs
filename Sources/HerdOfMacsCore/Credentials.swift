import Foundation
import CProcess

// Deliberately separate from Running: its general-purpose implementation writes
// stdout/stderr to disk and includes output in errors. Neither is safe here.
protocol SecretCapturing {
    func capture(arguments: [String], home: URL, gpgHome: String) throws -> String
}

/// `reason` is short enough for a report. Neither text holds dotsecenv's output.
struct SecretFailure: Error, CustomStringConvertible {
    let reason: String
    let description: String
    /// The GPG key is locked or missing, so the same read can work after the user unlocks it.
    var isLocked = false
}

struct SecretProcess: SecretCapturing {
    var environment: [String: String] = ProcessInfo.processInfo.environment
    var executable = "dotsecenv"
    var timeout: Double = 15

    private func command(home: URL, gpgHome: String) throws -> (String, [String: String]) {
        var runner = ProcessRunner(environment: environment.merging(["HOME": home.path]) { _, value in value })
        runner.environment["GNUPGHOME"] = gpgHome
        let binary: String
        do { binary = try runner.resolve(executable) }
        catch { throw VitalsError("dotsecenv is required. See the secret setup in README.md.") }
        return (binary, runner.environment)
    }

    func send(arguments: [String], input: Data, home: URL, gpgHome: String) throws {
        let (binary, environment) = try command(home: home, gpgHome: gpgHome)
        let status = SecretInputProcess(environment: environment, executable: binary, timeout: timeout)
            .send(arguments: arguments, input: input, home: home)
        try checkStatus(status)
    }

    func capture(arguments: [String], home: URL, gpgHome: String) throws -> String {
        let (binary, environment) = try command(home: home, gpgHome: gpgHome)
        let args = ([binary] + arguments).map { strdup($0) } + [nil]
        let env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { args.forEach { free($0) }; env.forEach { free($0) } }
        let capacity = 16 * 1024 + 1 // Include dotsecenv's output newline.
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: capacity)
        buffer.initialize(repeating: 0, count: capacity)
        defer { buffer.update(repeating: 0, count: capacity); buffer.deallocate() }
        var count = 0
        let status = mv_capture(binary, args, env, home.path, buffer, capacity, &count, timeout)
        try checkStatus(status, noPinentry: arguments.contains("--no-pinentry"))
        guard let text = String(bytes: UnsafeBufferPointer(start: buffer, count: count), encoding: .utf8) else {
            throw VitalsError("dotsecenv returned invalid UTF-8")
        }
        return text
    }

    private func checkStatus(_ status: Int32, noPinentry: Bool = false) throws {
        guard status == 0 else {
            let reason: String
            switch status {
            case 2: reason = "configuration unavailable or invalid"
            case 3: reason = "vault or secret unavailable"
            case 4: reason = "GPG operation failed; unlock the required key in your terminal if pinentry is needed"
            case 5, 7, 8: reason = "identity/login or secret access failed"
            case 6, 9: reason = "vault validation or cryptographic policy failed"
            case 124: reason = "operation timed out"
            default: reason = "operation failed (status \(status))"
            }
            // Never interpolate dotsecenv's output, arguments, or errors here.
            throw SecretFailure(reason: status == 4 ? "GPG key is locked or missing" : "dotsecenv: \(reason)", description: "dotsecenv: \(reason). Check your dotsecenv config, vault and GPG agent, then retry the command."
                + (noPinentry ? " No passphrase prompt was allowed." : ""), isLocked: status == 4)
        }
    }
}

struct Credentials {
    let token: String
    let chatID: String
    var botID: String { String(token.prefix { $0 != ":" }) }

    /// Never show a `dotsecenv` command instead: its config can list vaults relative to the current folder, so the
    /// same words can read another vault and unlock another key.
    static let unlockCommand = "herd unlock credentials"
    static let unlockHint = " · unlock: " + unlockCommand

    /// Why alerts cannot be sent, or nil when the secrets are readable. A locked key names the command that unlocks it.
    static func problem(_ paths: Paths, settings: Settings, process: SecretCapturing = SecretProcess()) -> String? {
        do { _ = try load(paths, settings: settings, process: process); return nil }
        catch { return (error as? SecretFailure)?.reason ?? "\(error)" }
    }

    /// The same lookups as `load`, except that GPG may ask for the passphrase.
    static func unlock(_ paths: Paths, settings: Settings, process: SecretProcess = SecretProcess(timeout: 300)) throws {
        var process = process
        // GPG shows a text prompt on this terminal. dotsecenv's own input is not one.
        if let terminal = ttyname(STDIN_FILENO) { process.environment["GPG_TTY"] = String(cString: terminal) }
        _ = try load(paths, settings: settings, process: process, pinentry: true)
    }
    /// Waits while the key is locked, so that the bot goes on by itself after the unlock. Returns nil when the job must stop.
    static func whenUnlocked(every seconds: Double = 30, stopping: () -> Bool = { mv_cancelled() != 0 },
                             waiting: () async -> Void = {}, _ load: () throws -> Credentials) async throws -> Credentials? {
        var told = false
        while !stopping() {
            do { return try load() } catch let failure as SecretFailure where failure.isLocked {
                if !told { told = true; log("The bot waits until it can read its Telegram token", error: failure, level: .WARN) }
            }
            if JobLog.current != nil { LogRotation.standard?.follow() }
            await waiting()
            let end = Date().addingTimeInterval(seconds)
            while Date() < end && !stopping() { try await Task.sleep(nanoseconds: UInt64(min(seconds, 0.25) * 1e9)) }
        }
        return nil
    }
    /// Where `load` reads, to compare with what the passphrase prompt says.
    static func sources(_ paths: Paths, settings: Settings) -> String {
        let config = settings.telegram, path = { credentialPath($0, home: paths.home) }, secrets = references(paths, settings)
        let key = CredentialKey(home: paths.home, settings: settings, runner: ProcessRunner()).fingerprint()
        return """
              Secrets:  \(secrets.token), \(secrets.chatID)
              Vault:    \(config?.dotsecenv_vault.map(path) ?? "the first in the config that has them")
              Config:   \(path(config?.dotsecenv_config ?? "~/.config/dotsecenv/config"))
              GPG key:  \(key ?? "unknown")
              Keyring:  \(path(config?.gpg_home ?? "~/.gnupg"))
            """
    }
    private static func references(_ paths: Paths, _ settings: Settings) -> (token: String, chatID: String) {
        (settings.telegram?.token_secret ?? "\(paths.secretNamespace)::TELEGRAM_TOKEN",
         settings.telegram?.chat_id_secret ?? "\(paths.secretNamespace)::TELEGRAM_CHAT_ID")
    }

    static func load(_ paths: Paths, settings: Settings, process: SecretCapturing = SecretProcess(), pinentry: Bool = false) throws -> Credentials {
        let config = settings.telegram, secrets = references(paths, settings)
        func get(_ reference: String) throws -> String {
            do {
                return try readSecret(reference, home: paths.home, config: config?.dotsecenv_config,
                                      vault: config?.dotsecenv_vault, gpgHome: config?.gpg_home, process: process, pinentry: pinentry)
            } catch let failure as SecretFailure where failure.isLocked && !pinentry {
                let key = CredentialKey(home: paths.home, settings: settings, runner: ProcessRunner()).fingerprint()
                throw SecretFailure(reason: failure.reason + unlockHint,
                                    description: "Cannot access \(key.map { "GPG key " + $0 } ?? "the GPG key"); run `\(unlockCommand)` in a terminal.", isLocked: true)
            }
        }
        let token = try get(secrets.token), chatID = try get(secrets.chatID)
        guard token.range(of: #"\A[0-9]+:[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil,
              chatID.range(of: #"\A-?[0-9]+\z"#, options: .regularExpression) != nil,
              let chat = Int64(chatID), chat != 0, String(chat) == chatID else {
            throw VitalsError("dotsecenv returned an invalid Telegram token or numeric chat ID; check the configured secret references")
        }
        return Credentials(token: token, chatID: chatID)
    }
}

func credentialPath(_ value: String, home: URL) -> String {
    value.hasPrefix("~/") ? home.path + "/" + value.dropFirst(2) : value
}

private func secretArguments(home: URL, config: String?, vault: String?) -> [String] {
    var arguments = ["--config", credentialPath(config ?? "~/.config/dotsecenv/config", home: home)]
    if let vault { arguments += ["--vault", credentialPath(vault, home: home)] }
    return arguments
}

func writeSecret(_ reference: String, password: String, home: URL, config: String?, vault: String?, gpgHome: String?,
                 process: SecretProcess = SecretProcess(timeout: 300)) throws {
    let arguments = secretArguments(home: home, config: config, vault: vault)
    let keyring = credentialPath(gpgHome ?? "~/.gnupg", home: home)
    do {
        // Listing checks dotsecenv's read path without retrieving a secret value.
        try process.send(arguments: ["--no-pinentry"] + arguments + ["secret", "get"], input: Data(), home: home, gpgHome: keyring)
    } catch {
        let configPath = credentialPath(config ?? "~/.config/dotsecenv/config", home: home)
        let selectedVault = vault.map { credentialPath($0, home: home) } ?? "the selected vault"
        throw VitalsError("Cannot read the restart vault. No password was stored.\nEnsure the vault exists and its path is listed under vault in the dotsecenv config.\n  Vault:   \(selectedVault)\n  Config:  \(configPath)\n\(error)")
    }
    var input = Data(password.utf8)
    defer { input.resetBytes(in: input.startIndex..<input.endIndex) }
    try process.send(arguments: (promptRefusal(by: ProcessInfo.processInfo.environment) == nil ? [] : ["--no-pinentry"]) + arguments + ["secret", "store", "--", reference], input: input, home: home, gpgHome: keyring)
}

func forgetSecret(_ reference: String, home: URL, config: String?, vault: String?, gpgHome: String?,
                  process: SecretProcess = SecretProcess(timeout: 300)) throws {
    try process.send(arguments: (promptRefusal() == nil ? [] : ["--no-pinentry"]) + secretArguments(home: home, config: config, vault: vault)
        + ["secret", "forget", "--ignore-not-found", "--", reference], input: Data(), home: home, gpgHome: credentialPath(gpgHome ?? "~/.gnupg", home: home))
}

/// dotsecenv lists names when it gets none.
func secretNames(home: URL, config: String?, vault: String?, gpgHome: String?, process: SecretCapturing) throws -> Set<String> {
    let text = try process.capture(arguments: ["--no-pinentry"] + secretArguments(home: home, config: config, vault: vault) + ["secret", "get"],
                                   home: home, gpgHome: credentialPath(gpgHome ?? "~/.gnupg", home: home))
    return Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
}

func readSecret(_ reference: String, home: URL, config: String?, vault: String?, gpgHome: String?,
                process: SecretCapturing, pinentry: Bool = false) throws -> String {
    // Raw output preserves numeric IDs and password whitespace; remove only the output newline.
    let value = try process.capture(arguments: (pinentry ? [] : ["--no-pinentry"]) + secretArguments(home: home, config: config, vault: vault) + ["secret", "get", "--", reference], home: home,
                                    gpgHome: credentialPath(gpgHome ?? "~/.gnupg", home: home))
    return value.utf8.last == 10 ? String(value.unicodeScalars.dropLast()) : value
}
