import Foundation
#if os(macOS)
import AppKit
#endif

struct DesktopApp {
    let name: String
    let identifier: String
    let url: URL
    let exited: () -> Bool
    let quit: () -> Bool
    let reopen: () async throws -> Void

    static func running() -> [DesktopApp] {
        #if os(macOS)
        let apps = [("Claude", "com.anthropic.claudefordesktop"), ("ChatGPT / Codex", "com.openai.codex"), ("HerdOfMacs", "com.herdofmacs.app")]
        return apps.compactMap { name, identifier in
            let matches = NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            guard matches.count == 1, let app = matches.first, let url = app.bundleURL else { return nil }
            let pid = app.processIdentifier
            guard pid > 0 else { return nil }
            return DesktopApp(name: name, identifier: identifier, url: url, exited: {
                // AppKit can cache isTerminated until the next main run loop turn.
                kill(pid, 0) == -1 && errno == ESRCH
            }, quit: { app.terminate() }, reopen: {
                let config = NSWorkspace.OpenConfiguration()
                config.activates = false
                config.promptsUserIfNeeded = false
                _ = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
            })
        }
        #else
        return []
        #endif
    }

    func version() -> String? {
        // Bundle caches its Info.plist across an in-place upgrade.
        guard let data = try? Data(contentsOf: url.appendingPathComponent("Contents/Info.plist")),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == identifier,
              let build = info["CFBundleVersion"] as? String, !build.isEmpty else { return nil }
        return (info["CFBundleShortVersionString"] as? String ?? "") + "/" + build
    }

    func restartIfChanged(from previous: String?, attempts: Int = 150) async throws -> Bool {
        guard let previous, let current = version() else { throw VitalsError("version check failed") }
        guard previous != current else { return false }
        if !exited() {
            guard quit() || exited() else { throw VitalsError("quit declined") }
            for _ in 0..<attempts {
                if exited() { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            guard exited() else { throw VitalsError("still running after quit request") }
        }
        guard version() == current else { throw VitalsError("app changed while quitting") }
        do { try await reopen() }
        catch { throw VitalsError("could not reopen") }
        return true
    }
}
