import Foundation
import CProcess
#if os(Linux)
import Glibc
#else
import Darwin
#endif

struct VitalsError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func terminalColor(_ text: String, _ code: Int, fd: Int32 = STDOUT_FILENO) -> String {
    let environment = ProcessInfo.processInfo.environment
    guard isatty(fd) == 1, environment["NO_COLOR"] == nil, environment["TERM"] != "dumb" else { return text }
    // Some terminal themes show color 31 as another color than red, so red is a fixed one of the 256.
    return "\u{001B}[\(code == 31 ? "38;5;196" : "\(code)")m\(text)\u{001B}[0m"
}
func stamp(_ date: Date = Date()) -> String {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: date)
}
func number(_ value: Double) -> String { String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value) }
func whole(_ value: Double) -> String { String(format: "%.0f", locale: Locale(identifier: "en_US_POSIX"), value.rounded(.down)) }
/// A limit as the user wrote it: 16, not 16.00.
func limit(_ value: Double) -> String { String(format: "%g", locale: Locale(identifier: "en_US_POSIX"), value) }
/// 45m, 1h or 3h 20m.
func span(_ seconds: Double) -> String {
    let minutes = Int(seconds / 60), hours = minutes / 60
    return hours == 0 ? "\(minutes)m" : minutes % 60 == 0 ? "\(hours)h" : "\(hours)h \(minutes % 60)m"
}
func atomicWrite(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(text.utf8).write(to: url, options: .atomic)
}
func readText(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
func commandJSON(_ output: String) -> [String: Any]? {
    guard let start = output.firstIndex(of: "{"), let end = output.lastIndex(of: "}"), start < end else { return nil }
    return (try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8))) as? [String: Any]
}
func capture(_ pattern: String, in text: String, group: Int = 1) -> String? {
    guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .anchorsMatchLines]),
          let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          group < match.numberOfRanges, let range = Range(match.range(at: group), in: text) else { return nil }
    return String(text[range])
}
func platformCheck() throws {
    #if !os(macOS)
    throw VitalsError("This command requires macOS. On Linux, herd starts, lists, opens and ends sessions, and restarts Macs.")
    #endif
}

struct Paths {
    let home: URL
    let repository: URL
    var config: URL
    var data: URL
    var secretNamespace = "herdofmacs"
    var database: URL { Self.current(data, "herdofmacs.db", legacy: "macvitals.db") }
    static let label = "com.herdofmacs"
    /// HerdOfMacs.app when `herd` runs from it. Its Resources folder then stands in for the checkout.
    var app: URL? {
        let contents = repository.deletingLastPathComponent(), app = contents.deletingLastPathComponent()
        return repository.lastPathComponent == "Resources" && contents.lastPathComponent == "Contents" && app.pathExtension == "app" ? app : nil
    }
    var installedAppVersion: String? { app.flatMap(Self.appVersion) }
    static func appVersion(_ app: URL) -> String? {
        NSDictionary(contentsOf: app.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
    }
    /// The version of the bot that runs now. It can be older than the installed one until it restarts.
    func botVersion(_ runner: Running) -> String? {
        guard let state = try? runner.output("launchctl", ["print", "gui/\(getuid())/\(Self.label).bot"], timeout: 5),
              let pid = capture(#"^\s*pid = (\d+)"#, in: state) else { return nil }
        let start = "\(pid) herd ", ready = readText(data.appendingPathComponent("bot_ready")).trimmingCharacters(in: .whitespacesAndNewlines)
        return ready.hasPrefix(start) ? String(ready.dropFirst(start.count)) : nil
    }
    var program: URL { app?.appendingPathComponent("Contents/Helpers/herd") ?? repository.appendingPathComponent("bin/herd") }

    // The project was called macvitals. A self-update replaces the binary before
    // anyone runs `herd install`, so old names stay in use until it moves them.
    static func current(_ parent: URL, _ name: String, legacy: String) -> URL {
        let new = parent.appendingPathComponent(name), old = parent.appendingPathComponent(legacy)
        let fm = FileManager.default
        return !fm.fileExists(atPath: new.path) && fm.fileExists(atPath: old.path) ? old : new
    }

    init(environment: [String: String] = ProcessInfo.processInfo.environment, repository: URL? = nil) throws {
        home = URL(fileURLWithPath: environment["HOME"] ?? NSHomeDirectory())
        config = environment["HERDOFMACS_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? Self.current(home.appendingPathComponent(".config"), "herdofmacs", legacy: "macvitals")
        data = environment["HERDOFMACS_DATA_DIR"].map { URL(fileURLWithPath: $0) }
            ?? Self.current(home.appendingPathComponent(".local/share"), "herdofmacs", legacy: "macvitals")
        if environment["HERDOFMACS_CONFIG_DIR"] == nil, config.lastPathComponent == "macvitals" { secretNamespace = "macvitals" }
        if let repository { self.repository = repository; return }
        // argv[0] is a bare name when the shell finds herd on PATH.
        let executable = (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
        // The app always uses its own files, so a leftover HERDOFMACS_DIR cannot mix two versions.
        // The Linux archive has them in lib/herdofmacs.
        for folder in ["Resources", "lib/herdofmacs"] {
            let resources = executable.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent(folder)
            if FileManager.default.fileExists(atPath: resources.appendingPathComponent("config.example.yaml").path) {
                self.repository = resources; return
            }
        }
        if let explicit = environment["HERDOFMACS_DIR"] {
            self.repository = URL(fileURLWithPath: explicit).standardizedFileURL; return
        }
        for start in [executable.deletingLastPathComponent(), URL(fileURLWithPath: FileManager.default.currentDirectoryPath)] {
            var candidate = start
            while candidate.path != "/" {
                if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("config.example.yaml").path) {
                    self.repository = candidate; return
                }
                candidate.deleteLastPathComponent()
            }
        }
        throw VitalsError("Cannot locate the herdofmacs checkout. Set HERDOFMACS_DIR or run from the checkout.")
    }
}

struct ProcessResult {
    var status: Int32
    var output: String
    var timedOut: Bool = false
    var succeeded: Bool { status == 0 }
}
struct Invocation {
    var executable: String
    var arguments: [String] = []
    var directory: URL? = nil
    var timeout: Double = 60
    var logFile: URL? = nil
    var interactive = false
    /// Start without this app's macOS permissions.
    var disclaim = false
}
protocol Running { func run(_ invocation: Invocation) throws -> ProcessResult }

struct ProcessRunner: Running {
    var environment: [String: String]
    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
        let home = environment["HOME"] ?? NSHomeDirectory()
        // launchd does not read shell profiles. pnpm's global commands
        // (`pnpm update -g`) refuse to run unless PNPM_HOME/bin is on PATH.
        let pnpmHome = environment["PNPM_HOME"] ?? "\(home)/Library/pnpm"
        self.environment["PNPM_HOME"] = pnpmHome
        self.environment["PATH"] = "\(home)/.local/bin:\(home)/.cargo/bin:\(home)/.local/share/mise/shims:\(pnpmHome)/bin:/opt/homebrew/bin:/opt/homebrew/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:" + (environment["PATH"] ?? "")
        self.environment["GIT_TERMINAL_PROMPT"] = "0"
        self.environment["HOMEBREW_NO_ENV_HINTS"] = "1"
        // topgrade asks "Continue?" on the first run of a major release and fails without a terminal.
        self.environment["TOPGRADE_SKIP_BRKC_NOTIFY"] = "true"
        // Only this process writes the job's log. A `herd` it starts answers in text.
        self.environment.removeValue(forKey: JobLog.variable)
        // Legacy exports must not leak into updater or agent subprocesses.
        self.environment.removeValue(forKey: "TELEGRAM_TOKEN")
        self.environment.removeValue(forKey: "TELEGRAM_CHAT_ID")
    }
    func resolve(_ name: String) throws -> String {
        if name.contains("/") { return name }
        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            let path = String(directory) + "/" + name
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        throw VitalsError("Required executable not found: \(name)")
    }
    func run(_ invocation: Invocation) throws -> ProcessResult {
        let executable = try resolve(invocation.executable)
        // Interactive SSH must display the remote sudo prompt directly in the terminal.
        let output: URL? = invocation.interactive ? nil : invocation.logFile ?? FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        var fd = STDOUT_FILENO
        if let output {
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            fd = open(output.path, O_CREAT | O_WRONLY | O_APPEND | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw VitalsError("Cannot open process output: \(output.path)") }
        }
        defer {
            if let output { close(fd); if invocation.logFile == nil { try? FileManager.default.removeItem(at: output) } }
        }
        let args = ([executable] + invocation.arguments).map { strdup($0) } + [nil]
        let env = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { args.forEach { free($0) }; env.forEach { free($0) } }
        var timedOut: Int32 = 0
        let status = mv_run(executable, args, env,
                            invocation.directory?.path ?? FileManager.default.currentDirectoryPath,
                            fd, invocation.timeout, invocation.interactive ? 1 : 0, invocation.disclaim ? 1 : 0, &timedOut)
        if invocation.disclaim && status == -ENOTSUP {
            throw VitalsError("This macOS version cannot start \(invocation.executable) without herd's own permissions, so herd did not start it")
        }
        guard status >= 0 else { throw VitalsError("Cannot execute \(invocation.executable): \(String(cString: strerror(-status)))") }
        return ProcessResult(status: status, output: output.map(readText) ?? "", timedOut: timedOut != 0)
    }
}

extension Running {
    func output(_ executable: String, _ arguments: [String] = [], directory: URL? = nil, timeout: Double = 60, disclaim: Bool = false) throws -> String {
        let result = try run(Invocation(executable: executable, arguments: arguments, directory: directory, timeout: timeout, disclaim: disclaim))
        guard result.succeeded else { throw VitalsError("\(executable) exited \(result.status): \(result.output.prefix(1000))") }
        return result.output.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

final class JobLock {
    private var fd: Int32 = -1
    init(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw VitalsError("Cannot open job lock") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); fd = -1; throw VitalsError("Job already running") }
    }
    deinit { if fd >= 0 { flock(fd, LOCK_UN); close(fd) } }
    static func isHeld(_ url: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: url.path) else { return false }
        do { let lock = try JobLock(url); withExtendedLifetime(lock) {}; return false } catch { return true }
    }
}
