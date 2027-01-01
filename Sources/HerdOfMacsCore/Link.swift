import Foundation
import CProcess
#if os(macOS)
import CryptoKit
import Network
#endif

/// One JSON line on the connection between the gateway and a client.
struct LinkMessage: Codable, Equatable {
    /// The last two are only for `LockedPing`.
    enum Kind: String, Codable { case hello, welcome, waiting, refused, command, done, alive, locked, alert }
    static let version = 1
    var kind: Kind
    var version: Int? = nil, name: String? = nil
    /// The herd version of a client. `version` is only the protocol's.
    var release: String? = nil
    /// The last finished command.
    var last: Int64? = nil
    var topic: Int64? = nil, lostTopic: Int64? = nil
    var id: Int64? = nil, received: Double? = nil, text: String? = nil
    /// The command was sent to all Macs, so the reply goes to the main chat.
    var mainChat: Bool? = nil
}

#if os(macOS)
/// TCP with TLS, using a key that both Macs make from the bot token.
final class LinkConnection {
    static let port: UInt16 = 47600
    private static let maximumLine = 64 * 1024
    private let connection: NWConnection, inboxLimit: Int
    private let queue = DispatchQueue(label: "herdofmacs.link")
    private let lock = NSLock()
    private var buffer = Data(), inbox: [LinkMessage] = [], closed = false, badKey = false, heard = Date()

    static func parameters(token: String) -> NWParameters {
        let tls = NWProtocolTLS.Options(), options = tls.securityProtocolOptions
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: Data(token.utf8)), info: Data("herdofmacs link v1".utf8), outputByteCount: 32)
        let secret = key.withUnsafeBytes { DispatchData(bytes: $0) }, identity = Data("herd".utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, secret as __DispatchData, identity as __DispatchData)
        sec_protocol_options_append_tls_ciphersuite(options, tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!)
        sec_protocol_options_set_min_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        let tcp = NWProtocolTCP.Options()
        tcp.connectionTimeout = 8
        return NWParameters(tls: tls, tcp: tcp)
    }
    init(_ connection: NWConnection, inboxLimit: Int = 1000) {
        self.connection = connection; self.inboxLimit = inboxLimit
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .waiting(let error), .failed(let error):
                if case .tls = error { self?.locked { self?.badKey = true } }
                self?.close()
            case .cancelled: self?.locked { self?.closed = true }
            default: break
            }
        }
        connection.start(queue: queue)
        receive()
    }
    convenience init(host: String, port: UInt16, token: String) {
        self.init(NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: Self.parameters(token: token)))
    }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    var isOpen: Bool { locked { !closed } }
    var hasWrongKey: Bool { locked { badKey } }
    var lastHeard: Date { locked { heard } }
    /// `address:port` of the other side.
    var endpoint: String? {
        guard case .hostPort(let host, let port) = connection.endpoint else { return nil }
        let address = "\(host)".split(separator: "%").first.map(String.init) ?? ""
        return address.contains(":") ? "[\(address)]:\(port)" : "\(address):\(port)"
    }
    func close() { locked { closed = true }; connection.cancel() }
    func take() -> [LinkMessage] { locked { defer { inbox = [] }; return inbox } }
    func send(_ message: LinkMessage) {
        guard let data = try? JSONEncoder().encode(message) else { return }
        connection.send(content: data + Data([10]), completion: .contentProcessed { [weak self] in if $0 != nil { self?.close() } })
    }
    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty, !self.accept(data) { return self.close() }
            if complete || error != nil {
                if case .tls? = error { self.locked { self.badKey = true } }
                return self.close()
            }
            self.receive()
        }
    }
    private func accept(_ data: Data) -> Bool {
        locked {
            buffer.append(data); heard = Date()
            while let end = buffer.firstIndex(of: 10) {
                guard let message = try? JSONDecoder().decode(LinkMessage.self, from: buffer[buffer.startIndex..<end]), inbox.count < inboxLimit else { return false }
                inbox.append(message)
                buffer = Data(buffer[(end + 1)...])
            }
            return buffer.count <= Self.maximumLine
        }
    }
    /// The first message, or nil if none arrives in time.
    func first(within seconds: Double) async -> LinkMessage? {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if let message = locked({ inbox.isEmpty ? nil : inbox.removeFirst() }) { return message }
            guard isOpen else { return nil }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return nil
    }
}

/// On the gateway: accepts the owner's other Macs and passes their commands on.
final class LinkServer {
    let machines: Machines, tailnet: Tailnet
    /// The device ID behind a connection, or nil to refuse it.
    var identify: (String) -> String?
    private let lock = NSLock()
    private var telegram: Telegram, listener: NWListener?, address: String?
    /// When this Mac last began to listen without a break.
    private var listeningSince = Date(), lastCheck = Date()
    private(set) lazy var locked = LockedPingServer(machines: machines) { [unowned self] in current }
    /// This Mac's own name and topic.
    var own: (name: String, topic: TopicFile)?
    init(machines: Machines, tailnet: Tailnet, telegram: Telegram) {
        self.machines = machines; self.tailnet = tailnet; self.telegram = telegram
        identify = tailnet.owned
    }
    private var current: Telegram { lock.lock(); defer { lock.unlock() }; return telegram }
    /// A new token means a new key, so the other Macs connect again.
    func use(_ telegram: Telegram) {
        lock.lock(); defer { lock.unlock() }
        if telegram.credentials.token != self.telegram.credentials.token { listener?.cancel(); listener = nil }
        self.telegram = telegram
    }
    func listen(on host: String, port: UInt16 = LinkConnection.port) throws {
        let token = current.credentials.token, parameters = LinkConnection.parameters(token: token)
        parameters.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!)
        parameters.allowLocalEndpointReuse = true
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in
            let link = LinkConnection(connection)
            Task { await self?.serve(link, token: token) }
        }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard case .failed(let error) = state, let self else { return }
            log("The link for other Macs stopped", error: error)
            self.lock.lock(); if self.listener === listener { self.listener = nil }; self.lock.unlock()
        }
        listener.start(queue: DispatchQueue(label: "herdofmacs.link.listener"))
        lock.lock(); defer { lock.unlock() }
        guard telegram.credentials.token == token else { return listener.cancel() }
        self.listener?.cancel(); self.listener = listener; address = host
    }
    private func needsListener(_ host: String) -> Bool { lock.lock(); defer { lock.unlock() }; return listener == nil || address != host }
    /// After its own sleep or outage, this Mac cannot tell who else was away.
    func checked(running: Bool, _ now: Date = Date()) {
        lock.lock(); defer { lock.unlock() }
        if !running || now.timeIntervalSince(lastCheck) > 60 { listeningSince = now }
        lastCheck = now
        if !running { listener?.cancel(); listener = nil }
    }
    private var heardFor: Date { lock.lock(); defer { lock.unlock() }; return listeningSince }
    /// The main chat is for all Macs, so this one gets a topic too when another one joins.
    func createOwnTopic(_ name: String, _ topic: TopicFile) async throws {
        guard topic.current == nil, try machines.all().contains(where: { $0.state == .allowed }) else { return }
        let id = try await current.createTopic(name)
        try topic.save(id)
        try await current.inTopic(id).send(BotReply(naming: name, "✅ \(name) is the gateway. Send its commands here. In the main chat, commands such as /status go to all your Macs."))
    }
    func run() async {
        var triedTopic = Date.distantPast
        while !Task.isCancelled && mv_cancelled() == 0 {
            if let own, Date().timeIntervalSince(triedTopic) >= 60 {
                do { try await createOwnTopic(own.name, own.topic) }
                catch { triedTopic = Date(); log("Could not set up the gateway's topic", error: error) }
            }
            let status = tailnet.status()
            checked(running: status.state == .running)
            if status.state == .running, let host = status.address, needsListener(host) {
                do { try listen(on: host) } catch { log("Could not open the link for other Macs", error: error) }
            }
            do { try locked.listen(on: status.state == .running ? status.address : nil, identify: identify) }
            catch { log("Could not open the port for Macs with a locked key", error: error) }
            do { try await announce() } catch { log("Could not report the other Macs", error: error) }
            try? await Task.sleep(nanoseconds: 5_000_000_000)
        }
    }
    func serve(_ link: LinkConnection, token: String) async {
        defer { link.close() }
        guard let hello = await link.first(within: 15), hello.kind == .hello else { return }
        guard let endpoint = link.endpoint, let id = identify(endpoint) else { return log("Refused a connection from a device that is not the owner's Mac", level: .WARN) }
        guard hello.version == LinkMessage.version else {
            link.send(LinkMessage(kind: .refused, version: LinkMessage.version, text: "The gateway has a different herdofmacs version. Update both."))
            try? await Task.sleep(nanoseconds: 500_000_000)
            return
        }
        let name = String((hello.name ?? "Mac").filter { !$0.isNewline }.prefix(64))
        let release = hello.release.map { String($0.filter { !$0.isNewline }.prefix(64)) }
        var sent = hello.last ?? 0, told: LinkMessage?, triedTopic = Date.distantPast, alive = Date.distantPast
        do {
            try machines.contact(id, name: name, version: release, now: Date().timeIntervalSince1970)
            // A Mac with a replaced token may be a lost one.
            while link.isOpen && !Task.isCancelled && current.credentials.token == token && Date().timeIntervalSince(link.lastHeard) < Machines.contactLimit {
                let now = Date().timeIntervalSince1970
                for message in link.take() {
                    if message.kind == .done, let last = message.last { try machines.finished(id, upTo: last) }
                    try machines.contact(id, name: name, version: release, now: now)
                    if let lost = message.lostTopic, try machines.machine(id)?.topic == lost { try machines.set(id, topic: nil) }
                }
                if Date().timeIntervalSince(alive) >= 30 { alive = Date(); link.send(LinkMessage(kind: .alive)) }
                guard let machine = try machines.machine(id) else { return }
                var state = LinkMessage(kind: .waiting)
                if machine.state == .refused { state.kind = .refused; state.text = "You refused this Mac. Use /remove_client in the main chat to let it ask again." }
                if machine.state == .allowed {
                    if machine.topic == nil, Date().timeIntervalSince(triedTopic) >= 60 {
                        triedTopic = Date()
                        do {
                            let topic = try await current.createTopic(name)
                            try machines.set(id, topic: topic)
                            try await current.inTopic(topic).send(BotReply(naming: name, "✅ \(name) is allowed and connected. Send its commands here, such as /status."))
                        } catch { log("Could not set up a topic", error: error) }
                    }
                    guard let topic = try machines.machine(id)?.topic else { try await Task.sleep(nanoseconds: 500_000_000); continue }
                    state = LinkMessage(kind: .welcome, topic: topic)
                }
                if state != told { told = state; link.send(state) }
                if state.kind == .welcome {
                    for command in try machines.waiting(for: id, after: sent, now: now) {
                        link.send(LinkMessage(kind: .command, id: command.id, received: command.received, text: command.text, mainChat: command.mainChat ? true : nil))
                        sent = command.id
                    }
                }
                try await Task.sleep(nanoseconds: 300_000_000)
            }
        } catch { log("The link to \(name) stopped", error: error) }
    }
    /// Messages about joining, connecting and going idle. State is saved only after Telegram accepts one.
    func announce(_ date: Date = Date()) async throws {
        let now = date.timeIntervalSince1970, telegram = current
        for command in try machines.expired(now) {
            if let machine = try machines.machine(command.machine), let topic = machine.topic {
                try await telegram.inTopic(topic).send(BotReply(naming: machine.name, "⌛ \(machine.name) was away for too long, so this did not run: \(command.text)"))
            }
            try machines.drop(command)
        }
        for machine in try machines.all() {
            let age = now - machine.lastSeen
            if machine.state == .asking {
                try await telegram.send(BotReply(naming: machine.name, "\(machine.name) wants to join. Allow it only if you just set it up.", buttons: [[
                    .init(text: "Allow", data: "/allow_machine \(machine.id)"), .init(text: "Refuse", data: "/refuse_machine \(machine.id)")]]))
                // The owner can answer before this line runs.
                if try machines.machine(machine.id)?.state == .asking { try machines.set(machine.id, state: .waiting) }
            }
            guard machine.state == .allowed else { continue }
            let chat = machine.topic.map(telegram.copy(inTopic:)) ?? telegram
            // Its last contact from before a restart is not a return.
            if machine.announced == "locked", machine.lastSeen <= locked.lastPing(machine.id) { continue }
            if machine.announced != "connected", age <= Machines.contactLimit, machine.announced.isEmpty || now - machine.connectedSince >= Machines.steadyAfter {
                if machine.announced.isEmpty { try await telegram.send(BotReply(naming: machine.name, "👋 \(machine.name) joined"), silent: true) }
                else { try await chat.send(BotReply(naming: machine.name, "🟢 \(machine.name) is connected again"), silent: true) }
                try machines.set(machine.id, announced: "connected")
            } else if machine.announced == "connected", age > Machines.idleAfter, date.timeIntervalSince(heardFor) > Machines.idleAfter {
                try await chat.send(BotReply(naming: machine.name, "💤 \(machine.name) is idle, last seen \(Outage.clock(machine.lastSeen))"), silent: true)
                try machines.set(machine.id, announced: "idle")
            }
        }
    }
}

/// On a client: finds the gateway and receives commands from it.
final class LinkClient {
    let machine: String, tailnet: Tailnet, topic: TopicFile, problemFile: URL
    var candidates: () -> [Tailnet.Node]?
    var port = LinkConnection.port, retry: UInt64 = 5_000_000_000
    var report: (BotReply) async throws -> Void = { _ in }
    private let lock = NSLock()
    private var token: String, pending: [LinkMessage] = [], finished: Int64
    init(machine: String, token: String, tailnet: Tailnet, topic: TopicFile, problemFile: URL, last: Int64) {
        self.machine = machine; self.token = token; self.tailnet = tailnet; self.topic = topic; self.problemFile = problemFile; finished = last
        candidates = {
            let status = tailnet.status()
            return status.state == .running ? status.macs : nil
        }
    }
    private func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }
    func use(token: String) { locked { self.token = token } }
    /// As Telegram's getUpdates: an offset confirms everything before it.
    func poll(offset: Int64, chat: Int64, wait: Double = 10) async throws -> [BotUpdate] {
        locked { finished = max(finished, offset - 1); pending.removeAll { $0.id! < offset } }
        let end = Date().addingTimeInterval(wait)
        while true {
            let updates = locked { pending.map { message in
                BotUpdate(update_id: message.id!, message: .init(chat: .init(id: chat), text: message.text, date: message.received, answerAs: message.mainChat == true ? machine : nil), callback_query: nil)
            } }
            if !updates.isEmpty || Date() >= end || mv_cancelled() != 0 { return updates }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }
    func run() async {
        var delay = retry, lost: TimeInterval = 0, tick = Date()
        while !Task.isCancelled && mv_cancelled() == 0 {
            if tailnet.fullyAwake(), let nodes = candidates() {
                let (link, problem, first) = await find(nodes)
                if let link {
                    lost = 0
                    if await receive(link, first: first) { delay = retry }
                } else {
                    // Sleep does not count, so a long gap adds little.
                    lost += min(Date().timeIntervalSince(tick), 90)
                    if lost >= Machines.idleAfter { await tell(problem) }
                }
            }
            tick = Date()
            try? await Task.sleep(nanoseconds: delay)
            delay = min(delay * 2, 60_000_000_000)
        }
    }
    /// Reports each problem once, across restarts.
    @discardableResult private func tell(_ problem: [ReportBlock.Span]) async -> Bool {
        let text = problem.map(\.plain).joined()
        guard readText(problemFile) != text else { return true }
        do { try await report(BotReply(blocks: [.formatted([.text("⚠️ "), .bold(machine), .text(" gets no commands. ")] + problem)])); try atomicWrite(text, to: problemFile); return true }
        catch { log("Could not report the link problem", error: error); return false }
    }
    /// Asks every Mac at once. Two gateways would share one set of commands, so then it uses neither.
    func find(_ nodes: [Tailnet.Node]) async -> (LinkConnection?, [ReportBlock.Span], LinkMessage?) {
        let (token, last) = locked { (self.token, finished) }
        var found: [(Tailnet.Node, LinkConnection, LinkMessage)] = [], wrongKey: [String] = []
        await withTaskGroup(of: (Tailnet.Node, LinkConnection, LinkMessage?).self) { group in
            for node in nodes {
                group.addTask { [machine, port] in
                    let link = LinkConnection(host: node.address, port: port, token: token)
                    link.send(LinkMessage(kind: .hello, version: LinkMessage.version, name: machine, release: Application.release, last: last))
                    return (node, link, await link.first(within: 10))
                }
            }
            for await (node, link, reply) in group {
                if let reply { found.append((node, link, reply)) } else { if link.hasWrongKey { wrongKey.append(node.name) }; link.close() }
            }
        }
        if found.count == 1 { return (found[0].1, [], found[0].2) }
        found.forEach { $0.1.close() }
        func names(_ macs: [String], _ separator: String) -> [ReportBlock.Span] {
            Array(macs.sorted().map { [ReportBlock.Span.bold($0)] }.joined(separator: [.text(separator)]))
        }
        if found.count > 1 { return (nil, [.text("Two Macs say that they are the gateway: ")] + names(found.map(\.0.name), " and ") + [.text(". Set telegram.role to client on one.")], nil) }
        if !wrongKey.isEmpty { return (nil, names(wrongKey, ", ") + [.text(" has a different bot token. Store the same token on both Macs.")], nil) }
        return (nil, [.text("I can't reach the gateway over Tailscale. Check that it is on and that telegram.role is gateway there. If it just restarted, run \(Credentials.unlockCommand) there.")], nil)
    }
    /// Runs until the connection ends. Returns whether the gateway accepted this one.
    private func receive(_ link: LinkConnection, first: LinkMessage?) async -> Bool {
        defer { link.close() }
        // Confirms again on each connection: the last one may have dropped too early.
        var confirmed: Int64 = 0, alive = Date(), refusal: String?, told = Date.distantPast, accepted = false
        var messages = [first].compactMap { $0 }
        while !messages.isEmpty || link.isOpen && !Task.isCancelled && Date().timeIntervalSince(link.lastHeard) < Machines.contactLimit {
            messages += link.take()
            for message in messages {
                if message.kind == .welcome || message.kind == .waiting {
                    accepted = true; refusal = nil
                    try? FileManager.default.removeItem(at: problemFile)
                }
                switch message.kind {
                case .welcome: if let id = message.topic, topic.current != id { try? topic.save(id) }
                case .refused: refusal = message.text ?? "The gateway refused it."
                case .command:
                    guard let id = message.id, message.text != nil else { continue }
                    locked { if id > finished && !pending.contains(where: { $0.id == id }) { pending.append(message) } }
                default: break
                }
            }
            messages = []
            if let problem = refusal, Date().timeIntervalSince(told) >= 60 {
                told = Date()
                if await tell([.text(problem)]) { refusal = nil }
            }
            let done = locked { finished }
            if done > confirmed { confirmed = done; link.send(LinkMessage(kind: .done, last: done)) }
            if Date().timeIntervalSince(alive) >= 30 {
                alive = Date()
                if tailnet.fullyAwake() { link.send(LinkMessage(kind: .alive, lostTopic: topic.lost)) }
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return accepted
    }
}

/// Sends to Telegram, and takes commands from the gateway.
struct LinkedTransport: BotTransport {
    let telegram: Telegram, client: LinkClient
    var chatID: String { telegram.chatID }
    func poll(offset: Int64) async throws -> [BotUpdate] { try await client.poll(offset: offset, chat: Int64(chatID)!) }
    /// The gateway sets the shared command menu.
    func configure() async throws {}
    func typing() async throws { try await telegram.typing() }
    func send(_ text: String) async throws { try await telegram.send(text) }
    func send(_ reply: BotReply) async throws { try await telegram.send(reply) }
    func document(_ file: URL, caption: String) async throws { try await telegram.document(file, caption: caption) }
    func answer(callback id: String) async throws { try await telegram.answer(callback: id) }
    func inMainChat(naming machine: String) -> BotTransport { telegram.inMainChat(naming: machine) }
}
#endif
