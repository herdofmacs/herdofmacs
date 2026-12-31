#if os(macOS)
import Foundation
import HerdOfMacsCore

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var sample: MetricSample = [:]
    @Published private(set) var dashboard: Dashboard
    @Published private(set) var updating = false
    @Published private(set) var updateMessage: String?
    private let monitor: Monitor
    private let queue = DispatchQueue(label: "com.herdofmacs.monitor", qos: .utility)
    private var latestRelease: String?
    nonisolated private static let updateLog = URL(fileURLWithPath: "/tmp/herdofmacs-update-app.log")

    init() throws {
        monitor = try Monitor()
        dashboard = monitor.dashboard(latestRelease: nil)
    }
    var version: String { monitor.version ?? "" }

    func start() {
        measure()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh() } }.tolerance = 10
        checkRelease()
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in Task { @MainActor in self?.checkRelease() } }.tolerance = 300
    }
    func checkRelease() {
        Task { if let release = await Monitor.latestRelease() { latestRelease = release; refresh() } }
    }
    private func measure() {
        queue.async { [monitor] in
            let (sample, next) = monitor.sample()
            Task { @MainActor in
                self.sample = sample
                try? await Task.sleep(for: .seconds(next), tolerance: .seconds(next / 10))
                self.measure()
            }
        }
    }
    func refresh() {
        queue.async { [monitor, latestRelease] in
            let dashboard = monitor.dashboard(latestRelease: latestRelease)
            Task { @MainActor in self.dashboard = dashboard }
        }
    }
    /// `herd update --app` installs the new version with Homebrew, then quits and reopens this app.
    func update() {
        updating = true
        updateMessage = nil
        let process = Process()
        process.executableURL = monitor.program
        process.arguments = ["update", "--app"]
        FileManager.default.createFile(atPath: Self.updateLog.path, contents: nil, attributes: [.posixPermissions: 0o600])
        // A file, because the process outlives this app and could not write to its pipe.
        if let log = try? FileHandle(forWritingTo: Self.updateLog) { process.standardOutput = log; process.standardError = log }
        process.terminationHandler = { finished in
            let output = (try? String(contentsOf: Self.updateLog, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Task { @MainActor in
                self.updating = false
                self.updateMessage = [0, Monitor.updateRefused].contains(finished.terminationStatus) ? output : "The update failed. See \(Self.updateLog.path)"
                self.refresh()
            }
        }
        do { try process.run() } catch { updating = false; updateMessage = "The update could not start: \(error.localizedDescription)" }
    }
}
#endif
