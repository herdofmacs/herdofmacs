#if os(macOS)
import AppKit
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
    private let follower: UpdateFollower
    private var following = false
    nonisolated private static let updateLog = URL(fileURLWithPath: "/tmp/herdofmacs-update-app.log")

    init() throws {
        monitor = try Monitor()
        follower = try UpdateFollower()
        dashboard = monitor.dashboard(latestRelease: nil)
    }
    var version: String { monitor.version ?? "" }

    func start() {
        measure()
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in Task { @MainActor in self?.refresh(); self?.follow() } }.tolerance = 10
        checkRelease()
        Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in Task { @MainActor in self?.checkRelease() } }.tolerance = 300
    }
    func checkRelease() {
        Task { if let release = await Monitor.latestRelease() { latestRelease = release; refresh() } }
    }
    /// Moves everything to a version that `brew upgrade` installed, and then this app too.
    private func follow() {
        guard !following, !updating else { return }
        following = true
        Task {
            let result = await Task.detached { [follower] in await follower.follow() }.value
            following = false
            switch result {
            case .nothing: break
            case .failed(let text): updateMessage = text; refresh()
            case .reopen:
                let open = Process()
                open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                // A second copy starts before this one ends, so that a failure leaves the apple in the menu bar.
                open.arguments = ["-n", "-g", Bundle.main.bundlePath]
                do { try open.run() } catch { return NSLog("Cannot reopen HerdOfMacs: %@", "\(error)") }
                open.waitUntilExit()
                if open.terminationStatus == 0 { NSApp.terminate(nil) }
            }
        }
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
    func toggleTailscale() {
        guard let on = dashboard.tailscale else { return }
        do { try monitor.setTailscale(!on) } catch { updateMessage = "\(error)" }
        refresh()
    }
    /// `herd run update --app` installs the new version with Homebrew, then quits and reopens this app.
    func update() {
        updating = true
        updateMessage = nil
        let process = Process()
        process.executableURL = monitor.program
        process.arguments = ["run", "update", "--app"]
        FileManager.default.createFile(atPath: Self.updateLog.path, contents: nil, attributes: [.posixPermissions: 0o600])
        // A file, because the process outlives this app and could not write to its pipe.
        if let log = try? FileHandle(forWritingTo: Self.updateLog) { process.standardOutput = log; process.standardError = log }
        process.terminationHandler = { finished in
            let output = (try? String(contentsOf: Self.updateLog, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            Task { @MainActor in
                self.updating = false
                self.updateMessage = Monitor.updateResult(status: finished.terminationStatus, log: output, path: Self.updateLog.path)
                self.refresh()
            }
        }
        do { try process.run() } catch { updating = false; updateMessage = "The update could not start: \(error.localizedDescription)" }
    }
}
#endif
