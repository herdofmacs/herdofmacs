import Foundation

/// macOS App Management, which the updater needs to replace other apps.
struct AppManagement {
    enum Access: String { case granted, denied, unknown }
    let paths: Paths
    let runner: Running
    private var record: URL { paths.data.appendingPathComponent("app_management") }

    /// macOS asks which app is responsible for a process. Run from Terminal, that is
    /// Terminal, so the test runs in a second `herd` that is responsible for itself.
    func check() throws -> Access {
        guard paths.app != nil else {
            throw VitalsError("Only HerdOfMacs.app has its own permissions. This herd runs from a checkout.")
        }
        let access = try test(disclaim: true)
        try atomicWrite(access.rawValue + "\n", to: record)
        return access
    }
    /// Whether an update started here cannot replace apps. An SSH session or a terminal has
    /// its own access, which topgrade inherits, so the app's answer alone does not decide.
    func blocksUpdate() throws -> Bool {
        guard try check() == .denied else { return false }
        return try test(disclaim: false) == .denied
    }
    private func test(disclaim: Bool) throws -> Access {
        Access(rawValue: try runner.output(paths.program.path, ["check", "permissions", "--probe"], timeout: 30, disclaim: disclaim)) ?? .unknown
    }
    /// Checks access and opens System Settings when it is missing.
    func request() throws -> (access: Access, message: String) {
        let access = try check()
        switch access {
        case .granted: return (access, "App Management is on for HerdOfMacs.")
        case .unknown: return (access, "App Management could not be tested: no app in /Applications belongs to you.")
        case .denied:
            _ = try? runner.output("open", ["x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles"])
            return (access, "App Management is off, so updates cannot replace other apps. Turn on HerdOfMacs in the System Settings page that just opened, then run herd check permissions again.")
        }
    }
    /// The last recorded result, or nil before the first check.
    func status() -> String? {
        guard let access = Access(rawValue: readText(record).trimmingCharacters(in: .whitespacesAndNewlines)),
              let date = try? FileManager.default.attributesOfItem(atPath: record.path)[.modificationDate] as? Date else { return nil }
        let checked = "checked \(stamp(date).prefix(10))"
        switch access {
        case .granted: return "🟢 On · \(checked)"
        case .denied: return "🟠 Off · \(checked) · Run herd check permissions on the Mac"
        case .unknown: return "⚪ Unknown · \(checked)"
        }
    }
    /// Creates and deletes a file in a few installed apps, as Homebrew does before it replaces an app.
    /// More than one, because macOS does not protect every app.
    static func probe(_ applications: URL = URL(fileURLWithPath: "/Applications")) -> Access {
        let fm = FileManager.default
        let apps = ((try? fm.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil)) ?? []).filter { app in
            guard app.pathExtension == "app", app.lastPathComponent != "HerdOfMacs.app",
                  let attributes = try? fm.attributesOfItem(atPath: app.path) else { return false }
            return attributes[.type] as? FileAttributeType == .typeDirectory && (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid()
        }.sorted { $0.path < $1.path }
        var access = Access.unknown
        for app in apps.prefix(5) {
            let file = app.appendingPathComponent(".herdofmacs-write-test").path
            let descriptor = open(file, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0o600)
            if descriptor < 0 {
                if errno == EPERM { return .denied }
                continue
            }
            close(descriptor)
            unlink(file)
            access = .granted
        }
        return access
    }
}
