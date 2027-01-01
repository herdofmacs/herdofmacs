#if os(macOS)
import Foundation
import Network

/// A Mac whose GPG key is locked cannot make the link's key, so it says so here. Tailscale encrypts the connection
/// and tells who calls. This port carries no command, token or topic, in either direction.
enum LockedPing {
    static let port: UInt16 = 47601
    /// In one call. The rest follow in the next, so that the client soon tries its key again.
    static let limit = 10
    static var parameters: NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 5
        return NWParameters(tls: nil, tcp: tcp)
    }

    /// On a client: tells every gateway, and deletes the saved messages that one of them passed on.
    static func send(to nodes: [Tailnet.Node], outbox: Outbox, port: UInt16 = port) async throws {
        let saved = try outbox.pending().prefix(limit)
        let done = await withTaskGroup(of: Int64.self) { group in
            for node in nodes {
                group.addTask {
                    let link = LinkConnection(NWConnection(host: NWEndpoint.Host(node.address), port: NWEndpoint.Port(rawValue: port)!, using: parameters))
                    defer { link.close() }
                    link.send(LinkMessage(kind: .locked))
                    guard await link.first(within: 10)?.kind == .done else { return 0 }
                    var done: Int64 = 0
                    for (id, reply) in saved {
                        link.send(LinkMessage(kind: .alert, id: id, text: String(reply.text.prefix(3800))))
                        guard let answer = await link.first(within: 15), answer.kind == .done, answer.last == id else { break }
                        done = id
                    }
                    return done
                }
            }
            return await group.reduce(0, max)
        }
        if done > 0 { try outbox.delete(upTo: done) }
    }
}

/// On the gateway: posts for a Mac whose GPG key is locked.
final class LockedPingServer {
    let machines: Machines, telegram: () -> Telegram
    private let lock = NSLock()
    private var listener: NWListener?, address: String?, open = 0, serving: Set<String> = [], heard: [String: Double] = [:]
    init(machines: Machines, telegram: @escaping () -> Telegram) { self.machines = machines; self.telegram = telegram }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    /// When the Mac last said that its key is locked.
    func lastPing(_ id: String) -> Double { locked { heard[id] ?? 0 } }

    /// Without an address, it stops.
    func listen(on host: String?, port: UInt16 = LockedPing.port, identify: @escaping (String) -> String?) throws {
        guard locked({ host == nil || self.listener == nil || address != host }) else { return }
        locked { self.listener?.cancel(); self.listener = nil }
        guard let host else { return }
        let parameters = LockedPing.parameters
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            // Anyone in the tailnet can connect, and each call starts a program to ask who it is.
            guard let self, self.locked({ if self.open >= 8 { return false }; self.open += 1; return true }) else { return connection.cancel() }
            let link = LinkConnection(connection, inboxLimit: 4)
            Task { await self.serve(link, identify: identify); self.locked { self.open -= 1 } }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .failed(let error) = state, let self else { return }
            log("The port for Macs with a locked key stopped", error: error)
            self.locked { if self.listener === listener { self.listener = nil } }
        }
        listener.start(queue: DispatchQueue(label: "herdofmacs.locked.listener"))
        locked { self.listener = listener; address = host }
    }
    private func serve(_ link: LinkConnection, identify: (String) -> String?) async {
        defer { link.close() }
        do {
            guard let endpoint = link.endpoint, let id = identify(endpoint), let machine = try machines.machine(id), machine.state == .allowed else {
                return log("Refused a locked-key message from a device that is not an allowed Mac", level: .WARN)
            }
            // A slow answer from Telegram must not let a second call post the same.
            guard locked({ serving.insert(id).inserted }) else { return }
            defer { locked { _ = serving.remove(id) } }
            guard await link.first(within: 10)?.kind == .locked else { return }
            let telegram = telegram(), chat = machine.topic.map(telegram.copy(inTopic:)) ?? telegram
            locked { heard[id] = Date().timeIntervalSince1970 }
            if machine.announced != "locked" {
                try await chat.send(BotReply(naming: machine.name, "🔒 \(machine.name) restarted herd with a locked GPG key, so it takes no commands. To unlock it, run \(Credentials.unlockCommand) in a terminal on that Mac."))
                try machines.set(id, announced: "locked")
            }
            link.send(LinkMessage(kind: .done, last: 0))
            for _ in 0..<LockedPing.limit {
                guard let alert = await link.first(within: 10), alert.kind == .alert, let number = alert.id, let text = alert.text else { return }
                try await chat.send(BotReply(text: String(text.prefix(3800))))
                link.send(LinkMessage(kind: .done, last: number))
            }
            // The client closes after it has read the last answer.
            _ = await link.first(within: 5)
        } catch { log("Could not pass on a message from a Mac with a locked key", error: error) }
    }
}
#endif
