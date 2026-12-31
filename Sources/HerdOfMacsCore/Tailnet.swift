import Foundation

/// Reads and repairs Tailscale through its command-line program.
struct Tailnet {
    enum State: String, Codable { case running, stopped, notRunning, needsLogin, starting, missing }
    struct Node: Equatable { let id: String, name: String, address: String }
    struct Status { var state: State; var address: String?; var macs: [Node] = [] }
    static let app = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"
    let runner: Running

    // The App Store version has no `tailscale` on PATH. Options on `up` fail when the
    // user has other settings, so it runs without any.
    func run(_ arguments: [String], timeout: Double = 15) -> ProcessResult? {
        // A `tailscale` left by an earlier install can start and then fail to find its app: 126 or 127.
        if let result = try? runner.run(Invocation(executable: "tailscale", arguments: arguments, timeout: timeout)),
           ![126, 127].contains(result.status) { return result }
        return try? runner.run(Invocation(executable: "/usr/bin/env", arguments: ["TAILSCALE_BE_CLI=1", Self.app] + arguments, timeout: timeout))
    }
    private func json(_ arguments: [String]) -> [String: Any]? { run(arguments).flatMap { commandJSON($0.output) } }

    func status() -> Status {
        guard let result = run(["status", "--json"]), result.status != 127 else { return Status(state: .missing) }
        guard let json = commandJSON(result.output), let backend = json["BackendState"] as? String else { return Status(state: .notRunning) }
        let states: [String: State] = ["Running": .running, "Stopped": .stopped, "NeedsLogin": .needsLogin, "NeedsMachineAuth": .needsLogin, "Starting": .starting]
        let own = json["Self"] as? [String: Any]
        let peers = (json["Peer"] as? [String: [String: Any]] ?? [:]).values.filter {
            $0["Online"] as? Bool == true && $0["OS"] as? String == "macOS" && ($0["Tags"] as? [String] ?? []).isEmpty
                && $0["UserID"] as? Int64 != nil && $0["UserID"] as? Int64 == own?["UserID"] as? Int64
        }
        return Status(state: states[backend] ?? .notRunning, address: (own?["TailscaleIPs"] as? [String])?.first,
                      macs: peers.compactMap { peer in
            guard let id = peer["ID"] as? String, let address = (peer["TailscaleIPs"] as? [String])?.first else { return nil }
            return Node(id: id, name: peer["HostName"] as? String ?? address, address: address)
        }.sorted { $0.id < $1.id })
    }
    /// The owner's devices by ID, online or not, each with its address and the first label of its
    /// MagicDNS name. Tailscale keeps that name unique in a tailnet, which the Mac's own name is not.
    func hosts() -> [String: (host: String, address: String)] {
        guard let json = json(["status", "--json"]), let user = (json["Self"] as? [String: Any])?["UserID"] as? Int64 else { return [:] }
        var hosts: [String: (host: String, address: String)] = [:]
        for peer in (json["Peer"] as? [String: [String: Any]] ?? [:]).values where peer["UserID"] as? Int64 == user && (peer["Tags"] as? [String] ?? []).isEmpty {
            guard let id = peer["ID"] as? String, let host = (peer["DNSName"] as? String)?.split(separator: ".").first, !host.isEmpty else { continue }
            hosts[id] = (host.lowercased(), (peer["TailscaleIPs"] as? [String])?.first ?? "")
        }
        return hosts
    }
    /// The owner's device behind a live connection; nil for anyone else's and for tagged devices.
    func owned(_ endpoint: String) -> String? {
        guard let own = json(["status", "--json"])?["Self"] as? [String: Any], let user = own["UserID"] as? Int64,
              let caller = json(["whois", "--json", endpoint]), let node = caller["Node"] as? [String: Any],
              (node["Tags"] as? [String] ?? []).isEmpty, (caller["UserProfile"] as? [String: Any])?["ID"] as? Int64 == user else { return nil }
        return node["StableID"] as? String
    }
    /// False during the brief wake-ups of a closed laptop, when the display stays off.
    func fullyAwake() -> Bool { (try? runner.output("pmset", ["-g", "systemstate"], timeout: 5))?.contains("Graphics") ?? true }
}

/// One period without Tailscale, saved so that a restart repeats nothing.
struct Outage: Codable, Equatable {
    enum Repair: Equatable { case open, up }
    var since: TimeInterval
    var state: Tailnet.State
    /// Seconds fully awake since then: sleep is not an outage.
    var awake: TimeInterval = 0
    var lastTick: TimeInterval
    var tries = 0
    var triedAt: TimeInterval = 0
    var leaveOff = false
    var postedAt: TimeInterval?
    static let grace: TimeInterval = 300, interval: TimeInterval = 3600

    mutating func repair(_ now: TimeInterval) -> Repair? {
        guard tries == 0 || (tries == 1 && awake >= Self.grace) || now - triedAt >= Self.interval else { return nil }
        switch state {
        case .notRunning: tries += 1; triedAt = now; return .open
        case .stopped where !leaveOff: tries += 1; triedAt = now; return .up
        default: return nil
        }
    }
    func shouldPost(_ now: TimeInterval) -> Bool {
        guard let postedAt else { return awake >= Self.grace }
        return now - postedAt >= Self.interval
    }
    func message(_ machine: String) -> String {
        let cause: String
        switch state {
        case .needsLogin: cause = "Tailscale needs you to sign in again. I can't fix that from here."
        case .stopped where leaveOff: cause = "Tailscale is turned off. I turned it on, and it went off again, so I leave it off. Turn it on at the Mac."
        case .stopped: cause = "Tailscale is turned off. I tried to turn it on \(tries) time\(tries == 1 ? "" : "s")."
        case .missing: cause = "Tailscale is not installed, or I can't run it."
        case .starting, .running: cause = "Tailscale is trying to connect."
        case .notRunning: cause = "Tailscale is not running. I tried to open it \(tries) time\(tries == 1 ? "" : "s")."
        }
        return "⚠️ \(machine) left the tailnet at \(Self.clock(since))\n\(cause)\nCommands can't pass through it. Alerts still work.\nNext message in 1 hour."
    }
    func recovery(_ machine: String, _ now: TimeInterval) -> String {
        "✅ \(machine) rejoined the tailnet at \(Self.clock(now)), after \(PowerEvents.duration(now - since))"
    }
    static func clock(_ time: TimeInterval) -> String { String(stamp(Date(timeIntervalSince1970: time)).dropFirst(11).prefix(5)) }
}

/// Repairs Tailscale and reports while it is down.
final class TailnetWatch {
    let tailnet: Tailnet, machine: String, file: URL
    let send: (BotReply) async throws -> Void
    init(tailnet: Tailnet, machine: String, file: URL, send: @escaping (BotReply) async throws -> Void) {
        self.tailnet = tailnet; self.machine = machine; self.file = file; self.send = send
    }
    private var turnedOnFile: URL { file.appendingPathExtension("on") }
    private func open() { _ = try? tailnet.runner.output("open", ["-g", "-a", "Tailscale"], timeout: 15) }
    func tick(_ date: Date = Date()) async {
        guard tailnet.fullyAwake() else { return }
        let now = date.timeIntervalSince1970, state = tailnet.status().state
        var saved = try? JSONDecoder().decode(Outage.self, from: Data(contentsOf: file))
        if state == .running {
            guard let outage = saved else { return }
            if outage.postedAt != nil || outage.awake >= Outage.grace {
                do { try await send(BotReply(naming: machine, outage.recovery(machine, now))) } catch { return log("Could not report the tailnet: \(error)") }
            }
            try? FileManager.default.removeItem(at: file)
            return
        }
        var outage = saved ?? Outage(since: now, state: state, lastTick: now)
        // Turned off again soon after herd turned it on: the user wants it off.
        if saved == nil, let on = Double(readText(turnedOnFile)), now - on < Outage.interval { outage.leaveOff = true }
        saved = nil
        // A longer gap means that the Mac slept or herd was stopped.
        outage.awake += min(max(0, now - outage.lastTick), 90)
        outage.lastTick = now; outage.state = state
        switch outage.repair(now) {
        case .open: open()
        case .up:
            if tailnet.run(["up"], timeout: 20)?.succeeded == true {
                outage.leaveOff = true
                try? atomicWrite("\(now)", to: turnedOnFile)
            }
            // Quit also turns Tailscale off, and `up` connects without its app. Opening a running app could show its window.
            if (try? tailnet.runner.run(Invocation(executable: "pgrep", arguments: ["-x", "Tailscale"], timeout: 5)))?.status == 1 { open() }
        case nil: break
        }
        if outage.shouldPost(now) {
            do { try await send(BotReply(naming: machine, outage.message(machine))); outage.postedAt = now } catch { log("Could not report the tailnet: \(error)") }
        }
        if let data = try? JSONEncoder().encode(outage) { try? atomicWrite(String(decoding: data, as: UTF8.self), to: file) }
    }
}
