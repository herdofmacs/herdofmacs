import XCTest
#if os(macOS)
import Network
#endif
@testable import HerdOfMacsCore

private let hour: TimeInterval = 3600

final class MachinesTests: TemporaryTest {
    func machines() throws -> Machines { Machines(try Database(paths.database)) }
    func updates(_ text: String) throws -> [BotUpdate] { try JSONDecoder().decode([BotUpdate].self, from: Data(text.utf8)) }

    func testTelegramRoles() throws {
        let alone = try Settings.parse("{}"), gateway = try Settings.parse("telegram: {role: gateway}")
        let client = try Settings.parse("telegram: {role: client}"), notifier = try Settings.parse("telegram: {role: notifier}")
        XCTAssertNil(alone.telegramRole)
        XCTAssertEqual([gateway, client, notifier].map(\.telegramRole), [.gateway, .client, .notifier])
        XCTAssertEqual([alone, gateway, client, notifier].map(\.runsBot), [true, true, true, false])
        XCTAssertThrowsError(try Settings.parse("telegram: {role: mini}"))
    }
    func testOldCommandsAreNotRun() async throws {
        let bot = FakeBot(); var commands: [String] = []
        let loop = try BotLoop(transport: bot, offsetFile: directory.appendingPathComponent("offset"), now: { Date(timeIntervalSince1970: 10_000) }) { command, _ in
            commands.append(command.name); return BotReply(text: "ran")
        }
        try await loop.process(updates("""
        [{"update_id":1,"message":{"chat":{"id":42},"date":6399,"text":"/run_update"}},
         {"update_id":2,"message":{"chat":{"id":42},"date":6400,"text":"/status"}}]
        """))
        XCTAssertEqual(commands, ["status"])
        XCTAssertEqual(bot.messages.count, 2)
        XCTAssertTrue(bot.messages[0].contains("Not run"))
    }
    func testTapsThatWaitedWhileTheBotWasAwayAreNotRun() async throws {
        let tap = try updates(#"[{"update_id":1,"callback_query":{"id":"a","data":"/run_update","message":{"chat":{"id":42}}}}]"#)
        for (away, expected) in [(hour + 1, 0), (hour - 1, 1)] {
            let folder = directory.appendingPathComponent("\(away)"); var runs = 0
            try atomicWrite("10000\n", to: folder.appendingPathComponent("last_poll"))
            let loop = try BotLoop(transport: FakeBot(), offsetFile: folder.appendingPathComponent("offset"), now: { Date(timeIntervalSince1970: 10_000 + away) }) { _, _ in runs += 1; return BotReply(text: "ran") }
            try await loop.process(tap)
            XCTAssertEqual(runs, expected)
        }
    }
    func testTopicChoosesTheMac() async throws {
        let store = try machines(), now = Date().timeIntervalSince1970
        try store.contact("nLAPTOP", name: "laptop", now: now); try store.set("nLAPTOP", topic: 7)
        let bot = FakeBot(); var local: [String] = []
        let loop = try BotLoop(transport: bot, offsetFile: directory.appendingPathComponent("offset"), route: { try store.route($0, topic: $1, own: nil, name: "mini", update: $2, received: $3) }) { command, _ in
            local.append(command.name); return BotReply(text: "local")
        }
        // Not allowed yet: a topic alone gives no access.
        try await loop.process(updates(#"[{"update_id":1,"message":{"chat":{"id":42},"message_thread_id":7,"text":"/run_update"}}]"#))
        XCTAssertEqual(try store.waiting(for: "nLAPTOP", after: 0, now: now), [])
        try store.set("nLAPTOP", state: .allowed)
        try await loop.process(updates("""
        [{"update_id":2,"message":{"chat":{"id":42},"message_thread_id":7,"text":"/status"}},
         {"update_id":3,"callback_query":{"id":"a","data":"/kill_session claude/x","message":{"chat":{"id":42},"message_thread_id":7}}},
         {"update_id":4,"message":{"chat":{"id":42},"message_thread_id":8,"text":"/run_update"}},
         {"update_id":5,"message":{"chat":{"id":42},"text":"/cpu"}}]
        """))
        XCTAssertEqual(try store.waiting(for: "nLAPTOP", after: 0, now: now).map(\.text), ["/status", "/kill_session claude/x", "/cpu"])
        XCTAssertEqual(local, ["cpu"])
        XCTAssertEqual(bot.messages.filter { $0.contains("No Mac uses this topic") }.count, 2)
    }
    func testMainChatIsForAllMacs() throws {
        let store = try machines(), now = Date(timeIntervalSince1970: 10_000)
        var update: Int64 = 0
        func route(_ text: String, topic: Int64? = nil) throws -> Routing {
            update += 1
            return try store.route(text, topic: topic, own: 5, name: "mini", update: update, received: now, now: now)
        }
        func waiting(_ id: String) throws -> [Machines.Command] { try store.waiting(for: id, after: 0, now: 10_000) }
        XCTAssertEqual(try route("/run_update").text, "/run_update", "a gateway without clients works alone")
        for (id, seen) in [("a", 9990.0), ("b", 9990.0), ("c", 5000.0), ("d", 9990.0)] {
            try store.contact(id, name: "mac-\(id)", now: seen)
            if id != "d" { try store.set(id, state: .allowed) }
        }
        // Read commands go to every connected Mac.
        let status = try route("/Status")
        XCTAssertEqual(status.text, "/Status"); XCTAssertEqual(status.place, .mainChat("mini"))
        XCTAssertEqual(status.reply?.text.contains("mac-c is offline"), true); XCTAssertEqual(status.reply?.text.contains("mac-a"), false)
        for id in ["a", "b"] { XCTAssertEqual(try waiting(id).map(\.text), ["/Status"]); XCTAssertEqual(try waiting(id).map(\.mainChat), [true]) }
        for id in ["c", "d"] { XCTAssertEqual(try waiting(id), []) }
        _ = try store.route("/Status", topic: nil, own: 5, name: "mini", update: update, received: now, now: now)
        XCTAssertEqual(try waiting("b").count, 1, "a repeated update is not queued twice")
        for name in ["vitals", "history 3", "get cpu", "load", "memory", "swap", "thermals", "list_outdated", "list o", "update_log", "list_directories"] {
            XCTAssertEqual(try route("/" + name).place, .mainChat("mini"), name)
        }
        for name in ["list_clients", "remove_client", "help", "allow_machine a", "nonsense", "list", "read_status"] {
            let once = try route("/" + name)
            XCTAssertEqual(once.text, "/" + name); XCTAssertEqual(once.place, .here); XCTAssertNil(once.reply)
        }
        // Commands for one Mac ask which one.
        let queued = try waiting("a").count
        for name in ["run_update", "list_sessions", "list-sessions", "list s", "kill_session", "new_session", "new_session --agent codex o/r"] {
            let picker = try route("/" + name)
            XCTAssertNil(picker.text)
            XCTAssertEqual(picker.reply?.buttons, [[.init(text: "mini", data: "/on here /\(name)")], [.init(text: "mac-a", data: "/on a /\(name)")],
                                                   [.init(text: "mac-b", data: "/on b /\(name)")], [.init(text: "💤 mac-c", data: "/on c /\(name)")]])
        }
        XCTAssertEqual(try waiting("a").count, queued)
        let long = try route("/new_session --agent claude owner/" + String(repeating: "x", count: 60))
        XCTAssertEqual(long.reply?.buttons, []); XCTAssertEqual(long.reply?.text.contains("topic"), true)
        let here = try route("/on here /new_session --agent codex o/r")
        XCTAssertEqual(here.text, "/new_session --agent codex o/r"); XCTAssertEqual(here.place, .ownTopic)
        XCTAssertNil(try route("/on a /new_session --agent codex o/r").text)
        XCTAssertEqual(try waiting("a").last?.text, "/new_session --agent codex o/r"); XCTAssertEqual(try waiting("a").last?.mainChat, false)
        XCTAssertEqual(try route("/on c /run_update").reply?.text.contains("mac-c is offline"), true)
        for bad in ["/on d /run_update", "/on a", "/on a update"] { XCTAssertThrowsError(try route(bad), bad) }
        // The gateway's own topic.
        let own = try route("/run_update", topic: 5)
        XCTAssertEqual(own.text, "/run_update"); XCTAssertEqual(own.place, .here)
    }
    func testEveryCommandHasAPlaceInTheMainChat() {
        let names = Set(BotCommand.all.map(\.name))
        XCTAssertTrue(Machines.targeted.isSubset(of: names))
        XCTAssertEqual(Machines.everywhere, names.subtracting(Machines.targeted).subtracting(["list_clients", "remove_client", "help"]))
    }
    func testCommandsForAnOfflineMacWaitOneHourAndRepeatsAreIgnored() throws {
        let store = try machines()
        try store.contact("a", name: "laptop", now: 1000); try store.set("a", topic: 7); try store.set("a", state: .allowed)
        let sent = Date(timeIntervalSince1970: 2000)
        let reply = try store.route("/run_update", topic: 7, own: nil, name: "mini", update: 5, received: sent, now: sent).reply
        XCTAssertTrue(try XCTUnwrap(reply).text.hasPrefix("laptop is offline"))
        _ = try store.route("/run_update", topic: 7, own: nil, name: "mini", update: 5, received: sent, now: sent)
        XCTAssertEqual(try store.waiting(for: "a", after: 0, now: 2000 + hour).count, 1)
        XCTAssertEqual(try store.waiting(for: "a", after: 0, now: 2001 + hour), [])
        XCTAssertEqual(try store.expired(2001 + hour).map(\.text), ["/run_update"])
    }
    func testListShowsContactAndRemovalForgetsWaitingCommands() throws {
        let store = try machines()
        for (id, seen) in [("a", 9950.0), ("b", 9500.0), ("c", 9000.0)] { try store.contact(id, name: id, now: seen); try store.set(id, state: .allowed) }
        try store.contact("d", name: "d", now: 9990)
        let lines = try store.list(gateway: "mini", version: "1", now: 10_000).plain.split(separator: "\n").map { String($0.prefix(12)) }
        XCTAssertEqual(lines.map { $0.prefix(1) }, ["🟢", "🟢", "🟡", "💤", "❔"])
        try store.enqueue("/run_update", for: "a", update: 1, received: 10_000, now: 10_000)
        try store.remove("a")
        XCTAssertEqual(try store.waiting(for: "a", after: 0, now: 10_000), [])
    }
    func testListShowsTheVersionOfEachMac() throws {
        try Database(paths.database).query("ALTER TABLE machines DROP COLUMN version")
        let store = try machines()
        try store.contact("a", name: "laptop", version: "0.11.0", now: 9990); try store.contact("b", name: "studio", now: 9990)
        for id in ["a", "b"] { try store.set(id, state: .allowed) }
        func lines() throws -> [String] { try store.list(gateway: "mini", version: "0.12.0", now: 10_000).plain.components(separatedBy: "\n") }
        XCTAssertEqual(try lines(), ["🟢 mini · 0.12.0 · gateway", "🟢 laptop · 0.11.0 · connected", "🟢 studio · version unknown · connected"])
        // It went back to a version that does not say which one it is.
        try store.contact("a", name: "laptop", now: 9995)
        XCTAssertEqual(try lines()[1], "🟢 laptop · version unknown · connected")
    }
    func testRemoveMachineUsesTheTailscaleNameAndFallsBackToTheID() async throws {
        let store = try machines()
        for (id, name) in [("nA", "Laptop"), ("nB", "Studio"), ("nC", "Old"), ("nD", "Twin")] { try store.contact(id, name: name, now: 1) }
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: #"""
        {"Self":{"UserID":7},"Peer":{
          "k1":{"ID":"nA","UserID":7,"DNSName":"Embo-MBP.tail1.ts.net.","TailscaleIPs":["100.64.0.2"],"Online":false},
          "k2":{"ID":"nB","UserID":7,"DNSName":"studio.tail1.ts.net.","TailscaleIPs":["100.64.0.3"]},
          "k3":{"ID":"nD","UserID":7,"DNSName":"studio.tail1.ts.net.","TailscaleIPs":["100.64.0.4"]},
          "k4":{"ID":"nZ","UserID":8,"DNSName":"other.tail1.ts.net.","TailscaleIPs":["100.64.0.9"]}}}
        """#) }
        let gateway = CommandDispatcher(paths: paths, settings: try Settings.parse("telegram: {role: gateway}"), runner: runner)
        let picker = try await gateway.reply(ParsedCommand("/remove_client"), ack: { _ in })
        XCTAssertEqual(picker.plain, """
        Remove which Mac? It then gets no commands.
          herd remove client embo-mbp
          herd remove client nC  # Old
          herd remove client nB  # studio 100.64.0.3
          herd remove client nD  # studio 100.64.0.4
        """)
        // Telegram shows the same names as the terminal.
        XCTAssertEqual(picker.buttons.map { $0[0].text }, ["embo-mbp", "Old", "studio 100.64.0.3", "studio 100.64.0.4"])
        do { _ = try await gateway.reply(ParsedCommand("/remove_client studio"), ack: { _ in }); XCTFail("Two Macs share the name") } catch {
            XCTAssertTrue(String(describing: error).contains("2 Macs are named studio"), "\(error)")
        }
        XCTAssertEqual(try store.all().count, 4)
        _ = try await gateway.reply(ParsedCommand("/remove_client Embo-MBP"), ack: { _ in })
        XCTAssertNil(try store.machine("nA"))
        XCTAssertEqual(try store.all().count, 3)
    }
    func testAllowAndRefuseButtonsAndCommandsElsewhere() async throws {
        let store = try machines(); try store.contact("nX", name: "studio", now: 1)
        func dispatcher(_ yaml: String) throws -> CommandDispatcher { CommandDispatcher(paths: paths, settings: try Settings.parse(yaml), runner: RecordingRunner()) }
        let main = try dispatcher("telegram: {role: gateway}")
        _ = try await main.reply(ParsedCommand("/allow_machine nX"), ack: { _ in })
        XCTAssertEqual(try store.machine("nX")?.state, .allowed)
        _ = try await main.reply(ParsedCommand("/refuse_machine nX"), ack: { _ in })
        XCTAssertEqual(try store.machine("nX")?.state, .refused)
        let picker = try await main.reply(ParsedCommand("/remove_client"), ack: { _ in })
        XCTAssertEqual(picker.buttons, [[.init(text: "studio", data: "/remove_client nX")]])
        _ = try await dispatcher("telegram: {role: client}").reply(ParsedCommand("/allow_machine nX"), ack: { _ in })
        XCTAssertEqual(try store.machine("nX")?.state, .refused)
    }
}

final class TailnetTests: TemporaryTest {
    let runner = RecordingRunner()
    var state = "Running", awake = true, autoRestart = true
    override func setUpWithError() throws {
        try super.setUpWithError()
        runner.respond = { [unowned self] call in
            if call.executable == "pmset" { return ProcessResult(status: 0, output: "Current System Capabilities are: CPU \(awake ? "Graphics " : "")Network") }
            if call.arguments.first == "whois" {
                let foreign = call.arguments.last!.hasPrefix("100.9"), tagged = call.arguments.last!.hasPrefix("100.8")
                return ProcessResult(status: 0, output: #"{"Node":{"StableID":"nA"\#(tagged ? #","Tags":["tag:x"]"# : "")},"UserProfile":{"ID":\#(foreign ? 9 : 1)}}"#)
            }
            guard call.arguments.first == "status" else { return ProcessResult(status: 0, output: "") }
            if state == "dead" { return ProcessResult(status: 1, output: "failed to connect") }
            return ProcessResult(status: 0, output: """
            Warning: version mismatch
            {"BackendState":"\(state)","Self":{"UserID":1,"TailscaleIPs":["100.1.1.1"]},"Peer":{
            "a":{"ID":"nA","HostName":"studio","OS":"macOS","Online":true,"UserID":1,"TailscaleIPs":["100.1.1.2"]},
            "b":{"ID":"nB","HostName":"off","OS":"macOS","Online":false,"UserID":1,"TailscaleIPs":["100.1.1.3"]},
            "c":{"ID":"nC","HostName":"friend","OS":"macOS","Online":true,"UserID":9,"TailscaleIPs":["100.1.1.4"]},
            "d":{"ID":"nD","HostName":"server","OS":"linux","Online":true,"UserID":1,"TailscaleIPs":["100.1.1.5"]}}}
            """)
        }
    }
    func testOnlyTheOwnersOnlineMacsCount() {
        let tailnet = Tailnet(runner: runner)
        XCTAssertEqual(tailnet.status().macs, [Tailnet.Node(id: "nA", name: "studio", address: "100.1.1.2")])
        XCTAssertEqual(tailnet.owned("100.1.1.2:5"), "nA")
        XCTAssertNil(tailnet.owned("100.9.1.2:5"))
        XCTAssertNil(tailnet.owned("100.8.1.2:5"))
    }
    func testBrokenCommandFallsBackToTheApp() {
        let working = runner.respond
        for status: Int32 in [126, 127] {
            runner.respond = { call in
                if call.executable == "tailscale" { return ProcessResult(status: status, output: "cannot execute: No such file or directory") }
                return try working(Invocation(executable: "tailscale", arguments: Array(call.arguments.dropFirst(2)), timeout: 1))
            }
            XCTAssertEqual(Tailnet(runner: runner).status().state, .running)
        }
        runner.respond = { call in ProcessResult(status: call.executable == "tailscale" ? 126 : 127, output: "") }
        XCTAssertEqual(Tailnet(runner: runner).status().state, .missing)
    }
    func watch() -> (TailnetWatch, RecordingMessenger) {
        let messenger = RecordingMessenger()
        return (TailnetWatch(tailnet: Tailnet(runner: runner), machine: "laptop", file: directory.appendingPathComponent("outage"), autoRestart: { self.autoRestart }, send: { try await messenger.send($0) }), messenger)
    }
    func at(_ minutes: Double) -> Date { Date(timeIntervalSince1970: 1_000_000 + minutes * 60) }
    func count(_ executable: String, _ argument: String) -> Int { runner.calls.filter { $0.executable == executable && $0.arguments.contains(argument) }.count }

    func testOutageIsRepairedReportedHourlyAndEndsOnce() async {
        let (watch, messenger) = watch(); state = "dead"
        for minute in 0...130 { await watch.tick(at(Double(minute))) }
        XCTAssertEqual(messenger.messages.count, 3) // after 5, 65 and 125 minutes
        XCTAssertEqual(count("open", "Tailscale"), 131)
        state = "Running"
        for minute in 131...133 { await watch.tick(at(Double(minute))) }
        XCTAssertEqual(messenger.messages.count, 4)
        XCTAssertTrue(messenger.messages[3].contains("rejoined"))
    }
    func testTurnedOffTailscaleIsTurnedOnEveryTimeWithoutOptions() async {
        let (watch, messenger) = watch()
        for minute in 0..<10 { state = minute % 2 == 0 ? "Stopped" : "Running"; await watch.tick(at(Double(minute))) }
        XCTAssertEqual(runner.calls.last { $0.arguments.first == "up" }?.arguments, ["up"])
        XCTAssertEqual(count("tailscale", "up"), 5)
        XCTAssertEqual(messenger.messages, [])
        XCTAssertEqual(count("open", "Tailscale"), 0) // its app was open all along
    }
    func testWithTheSettingOffTailscaleStaysOffUntilItChanges() async {
        let (watch, messenger) = watch(); autoRestart = false
        for (minute, down) in ["Stopped", "dead", "dead", "Stopped", "Stopped", "Stopped", "Stopped"].enumerated() { state = down; await watch.tick(at(Double(minute))) }
        XCTAssertEqual(count("tailscale", "up") + count("open", "Tailscale"), 0)
        XCTAssertEqual(messenger.messages.count, 1)
        XCTAssertTrue(messenger.messages[0].contains("I leave it off"), messenger.messages[0])
        autoRestart = true
        await watch.tick(at(7))
        XCTAssertEqual(count("tailscale", "up"), 1)
    }
    func testQuitTailscaleIsTurnedOnAndItsAppReopened() async {
        let working = runner.respond
        runner.respond = { $0.executable == "pgrep" ? ProcessResult(status: 1, output: "") : try working($0) }
        let (watch, _) = watch(); state = "Stopped"
        await watch.tick(at(0))
        XCTAssertEqual(count("tailscale", "up"), 1)
        XCTAssertEqual(count("open", "Tailscale"), 1)
    }
    func testFailedTurnOnIsTriedAgain() async {
        let working = runner.respond
        runner.respond = { $0.arguments.last == "up" ? ProcessResult(status: 1, output: "") : try working($0) }
        let (watch, messenger) = watch(); state = "Stopped"
        for minute in 0...10 { await watch.tick(at(Double(minute))) }
        XCTAssertEqual(count("tailscale", "up"), 11)
        XCTAssertTrue(messenger.messages[0].contains("I tried to turn it on 6 times"), messenger.messages[0])
    }
    func testClosedLaptopStaysQuiet() async {
        let (watch, messenger) = watch(); state = "dead"; awake = false
        for minute in 0...600 { await watch.tick(at(Double(minute))) }
        XCTAssertEqual(messenger.messages, []); XCTAssertEqual(count("open", "Tailscale"), 0)
        // Opened for a moment before and after a night's sleep.
        awake = true; await watch.tick(at(601)); await watch.tick(at(1200))
        state = "Running"; await watch.tick(at(1201))
        XCTAssertEqual(messenger.messages, [])
    }
    func testOutageWithoutInternetSendsOneSummary() async {
        let (watch, messenger) = watch(); state = "dead"; messenger.fail = true
        for minute in 0...200 { await watch.tick(at(Double(minute))) }
        messenger.fail = false; state = "Running"; await watch.tick(at(201))
        XCTAssertEqual(messenger.messages.count, 1)
        XCTAssertTrue(messenger.messages[0].contains("rejoined"))
    }
}

#if os(macOS)
final class LinkTests: TemporaryTest {
    let requests = NSLock()
    var sent: [(String, [String: Any])] = []
    var missingTopic: Int64?
    var tasks: [Task<Void, Never>] = []
    override func setUpWithError() throws {
        try super.setUpWithError()
        TelegramURLProtocol.handler = { [unowned self] request in
            let method = request.url!.lastPathComponent
            let fields = (try? JSONSerialization.jsonObject(with: Data(body(request).utf8)) as? [String: Any]) ?? [:]
            requests.lock(); defer { requests.unlock() }
            if let missingTopic, fields["message_thread_id"] as? Int64 == missingTopic {
                return (400, Data(#"{"ok":false,"description":"Bad Request: message thread not found"}"#.utf8))
            }
            sent.append((method, fields))
            let created = 100 + sent.filter { $0.0 == "createForumTopic" }.count
            return (200, Data(#"{"ok":true,"result":{"message_thread_id":\#(created),"has_topics_enabled":false}}"#.utf8))
        }
    }
    override func tearDownWithError() throws {
        tasks.forEach { $0.cancel() }; Thread.sleep(forTimeInterval: 0.5)
        TelegramURLProtocol.handler = nil
        try super.tearDownWithError()
    }
    func texts() -> [String] { requests.lock(); defer { requests.unlock() }; return sent.compactMap { $0.1["text"] as? String } }
    func telegram(_ token: String = "123:RIGHT") -> Telegram {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [TelegramURLProtocol.self]
        return Telegram(Credentials(token: token, chatID: "42"), session: URLSession(configuration: config))
    }
    func server(_ port: UInt16, folder: String = "main", id: String? = "nLAPTOP") throws -> LinkServer {
        let machines = Machines(try Database(directory.appendingPathComponent("\(folder)/herd.db")))
        let server = LinkServer(machines: machines, tailnet: Tailnet(runner: RecordingRunner()), telegram: telegram())
        server.identify = { _ in id }
        try server.listen(on: "127.0.0.1", port: port)
        return server
    }
    func client(_ port: UInt16, token: String = "123:RIGHT", last: Int64 = 0) -> LinkClient {
        let runner = RecordingRunner(); runner.respond = { _ in ProcessResult(status: 0, output: "Graphics") }
        let client = LinkClient(machine: "laptop", token: token, tailnet: Tailnet(runner: runner), topic: TopicFile(paths), problemFile: directory.appendingPathComponent("problem"), last: last)
        client.port = port; client.retry = 200_000_000
        client.candidates = { [Tailnet.Node(id: "nMAIN", name: "mini", address: "127.0.0.1")] }
        return client
    }
    func eventually(_ message: String, _ condition: () throws -> Bool) async throws {
        for _ in 0..<100 { if try condition() { return }; try await Task.sleep(nanoseconds: 100_000_000) }
        XCTFail(message)
    }
    func testJoinReceiveConfirmAndReconnect() async throws {
        let port = UInt16.random(in: 20000...40000), server = try server(port), client = client(port), store = server.machines
        tasks.append(Task { await client.run() })
        try await eventually("asks to join") { try store.machine("nLAPTOP")?.state == .asking }
        XCTAssertEqual(try store.machine("nLAPTOP")?.version, Application.release)
        try await server.announce()
        XCTAssertEqual(texts().filter { $0.contains("wants to join") }.count, 1)
        let question = try XCTUnwrap(sent.first { ($0.1["text"] as? String)?.contains("wants to join") == true }?.1)
        XCTAssertTrue((question["text"] as? String)?.hasPrefix("<b>laptop</b> wants") == true)
        XCTAssertNotNil(question["reply_markup"], "a formatted message keeps its buttons")
        try await server.announce()
        XCTAssertEqual(texts().filter { $0.contains("wants to join") }.count, 1)
        let now = Date().timeIntervalSince1970
        try store.enqueue("/early", for: "nLAPTOP", update: 1, received: now, now: now)
        let early = try await client.poll(offset: 0, chat: 42, wait: 1)
        XCTAssertEqual(early.count, 0, "nothing before Allow")
        try store.set("nLAPTOP", state: .allowed)
        try await eventually("gets a topic") { TopicFile(self.paths).current == 101 }
        try await eventually("the new topic starts with a message") { self.texts().contains { $0.contains("allowed and connected") } }
        requests.lock(); let requested = sent; requests.unlock()
        XCTAssertEqual(requested.first { ($0.1["text"] as? String)?.contains("allowed and connected") == true }?.1["message_thread_id"] as? Int, 101)
        XCTAssertEqual(requested.first { $0.0 == "setMySettings" }?.1["has_topic_sidebar"] as? Bool, true)
        let updates = try await client.poll(offset: 0, chat: 42)
        XCTAssertEqual(updates.map { $0.message?.text }, ["/early"])
        _ = try await client.poll(offset: updates[0].update_id + 1, chat: 42, wait: 0)
        try await eventually("confirmed commands are removed") { try store.waiting(for: "nLAPTOP", after: 0, now: now).isEmpty }
        // The topic was deleted in Telegram: messages still arrive, and a new topic follows.
        missingTopic = 101
        let sender = telegram(); TopicFile(paths).attach(to: sender, machine: "laptop")
        try await sender.send("alert")
        XCTAssertEqual(texts().last, "<b>laptop</b>: alert")
        XCTAssertEqual(TopicFile(paths).lost, 101)
    }
    func testWrongTokenAndForeignDevicesGetNothing() async throws {
        let port = UInt16.random(in: 20000...40000), server = try server(port)
        let wrong = await client(port, token: "123:WRONG").find([Tailnet.Node(id: "m", name: "mini", address: "127.0.0.1")])
        XCTAssertNil(wrong.0); XCTAssertTrue(wrong.1.map(\.plain).joined().contains("different bot token"), wrong.1.map(\.plain).joined())
        server.identify = { _ in nil }
        let foreign = await client(port).find([Tailnet.Node(id: "m", name: "mini", address: "127.0.0.1")])
        XCTAssertNil(foreign.0)
        XCTAssertEqual(try server.machines.all(), [])
    }
    private func lockedServer(_ state: Machines.State?, caller: String? = "nLAPTOP") throws -> (LinkServer, UInt16) {
        let server = try server(UInt16.random(in: 20000...40000)), port = UInt16.random(in: 40001...48000)
        if let state {
            try server.machines.contact("nLAPTOP", name: "laptop", now: Date().timeIntervalSince1970)
            try server.machines.set("nLAPTOP", state: state); try server.machines.set("nLAPTOP", topic: 7); try server.machines.set("nLAPTOP", announced: "connected")
        }
        try server.locked.listen(on: "127.0.0.1", port: port, identify: { _ in caller })
        return (server, port)
    }
    private let gateway = [Tailnet.Node(id: "nMAIN", name: "mini", address: "127.0.0.1")]
    private func saved(_ texts: String...) throws -> Outbox {
        let outbox = Outbox(paths: paths)
        for text in texts { try outbox.save(BotReply(text: text, buttons: [[.init(text: "Run", data: "/run_update")]])) }
        return outbox
    }
    func testALockedMacIsReportedOnceWithItsSavedAlertsUntilItReturns() async throws {
        let (server, port) = try lockedServer(.allowed), outbox = try saved("one", "two"), store = server.machines
        try await LockedPing.send(to: gateway, outbox: outbox, port: port)
        XCTAssertEqual(texts().count, 3, "\(texts())")
        XCTAssertTrue(texts()[0].hasPrefix("🔒 <b>laptop</b>") && texts()[0].contains("herd unlock credentials"), texts()[0])
        XCTAssertEqual(Array(texts().dropFirst()), ["one", "two"])
        XCTAssertTrue(sent.allSatisfy { $0.1["message_thread_id"] as? Int64 == 7 && $0.1["reply_markup"] == nil }, "its topic, and no buttons")
        XCTAssertTrue(try outbox.pending().isEmpty)
        try await LockedPing.send(to: gateway, outbox: outbox, port: port)
        // The contact from before the restart is recent, but it is no return, and a locked Mac is not idle.
        let now = Date().timeIntervalSince1970
        for second in [1.0, 80, 130, 700] { try await server.announce(Date(timeIntervalSince1970: now + second)) }
        XCTAssertEqual(texts().count, 3, "\(texts())")
        XCTAssertTrue(try store.list(gateway: "mini", version: "1", now: now + 700).plain.contains("🔒 laptop · version unknown · GPG key locked"))
        for second in stride(from: 800.0, through: 950, by: 30) { try store.contact("nLAPTOP", name: "laptop", now: now + second) }
        try await server.announce(Date(timeIntervalSince1970: now + 951))
        XCTAssertEqual(texts().last, "🟢 <b>laptop</b> is connected again")
    }
    func testOnlyAnAllowedMacCanSayThatItsKeyIsLocked() async throws {
        let outbox = try saved("alert")
        for (state, caller) in [(nil, "nLAPTOP"), (.asking, "nLAPTOP"), (.waiting, "nLAPTOP"), (.refused, "nLAPTOP"), (.allowed, nil), (.allowed, "nOTHER")] as [(Machines.State?, String?)] {
            let (server, port) = try lockedServer(state, caller: caller), before = try server.machines.all()
            try await LockedPing.send(to: gateway, outbox: outbox, port: port)
            XCTAssertEqual(try server.machines.all(), before, "\(String(describing: state))")
            try server.locked.listen(on: nil, identify: { _ in nil })
            if state != nil { try server.machines.remove("nLAPTOP") }
        }
        XCTAssertEqual(texts(), []); XCTAssertEqual(try outbox.pending().count, 1)
    }
    func testTheLockedPortRunsNoCommand() async throws {
        let (server, port) = try lockedServer(.allowed)
        for first in [LinkMessage(kind: .command, id: 1, text: "/run_update"), LinkMessage(kind: .hello, version: 1, name: "laptop"), LinkMessage(kind: .locked)] {
            let link = LinkConnection(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: LockedPing.parameters))
            link.send(first)
            let answer = await link.first(within: 5)
            XCTAssertEqual(answer, first.kind == .locked ? LinkMessage(kind: .done, last: 0) : nil)
            if first.kind == .locked {
                link.send(LinkMessage(kind: .command, id: 1, text: "/run_update"))
                let second = await link.first(within: 5)
                XCTAssertNil(second)
            }
            link.close()
        }
        XCTAssertEqual(texts().count, 1)
        XCTAssertTrue(try server.machines.waiting(for: "nLAPTOP", after: 0, now: 0).isEmpty)
    }
    func testAFailedAlertStaysSaved() async throws {
        let (server, port) = try lockedServer(.allowed), outbox = try saved("one", "two"), handler = TelegramURLProtocol.handler
        TelegramURLProtocol.handler = { request in body(request).contains("two") ? (500, Data(#"{"ok":false}"#.utf8)) : try handler!(request) }
        try await LockedPing.send(to: gateway, outbox: outbox, port: port)
        XCTAssertEqual(try outbox.pending().map(\.reply.text), ["two"])
        withExtendedLifetime(server) {}
    }
    func testTwoMainMacsAreBothRefused() async throws {
        let port = UInt16.random(in: 20000...40000); let server = try server(port)
        let node = Tailnet.Node(id: "m", name: "mini", address: "127.0.0.1"), other = Tailnet.Node(id: "s", name: "studio", address: "127.0.0.1")
        let result = await client(port).find([node, other])
        XCTAssertNil(result.0); XCTAssertTrue(result.1.map(\.plain).joined().contains("mini and studio"), result.1.map(\.plain).joined())
        withExtendedLifetime(server) {}
    }
    func testCommandFinishedBeforeTheConnectionDroppedIsConfirmedLater() async throws {
        let port = UInt16.random(in: 20000...40000), server = try server(port), store = server.machines, now = Date().timeIntervalSince1970
        try store.contact("nLAPTOP", name: "laptop", now: now); try store.set("nLAPTOP", state: .allowed)
        try store.enqueue("/run_update", for: "nLAPTOP", update: 1, received: now, now: now)
        let id = try XCTUnwrap(store.waiting(for: "nLAPTOP", after: 0, now: now).first?.id), client = client(port, last: id)
        tasks.append(Task { await client.run() })
        try await eventually("a finished command stays queued") { try store.waiting(for: "nLAPTOP", after: 0, now: now).isEmpty }
    }
    func testNewTokenEndsOpenConnections() async throws {
        let port = UInt16.random(in: 20000...40000), server = try server(port), store = server.machines, now = Date().timeIntervalSince1970
        try store.contact("nLAPTOP", name: "laptop", now: now); try store.set("nLAPTOP", state: .allowed)
        let link = await client(port).find([Tailnet.Node(id: "m", name: "mini", address: "127.0.0.1")]).0
        let open = try XCTUnwrap(link)
        server.use(telegram("123:NEW"))
        try await eventually("the old token still has a connection") { !open.isOpen }
    }
    func testRefusalIsReportedOnceAndFailedReportsAreNotRepeatedQuickly() async throws {
        let port = UInt16.random(in: 20000...40000)
        let parameters = LinkConnection.parameters(token: "123:RIGHT")
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let listener = try NWListener(using: parameters); defer { listener.cancel() }
        listener.newConnectionHandler = { connection in
            let link = LinkConnection(connection)
            Task {
                _ = await link.first(within: 5)
                link.send(LinkMessage(kind: .refused, text: "Update both."))
                try? await Task.sleep(nanoseconds: 300_000_000); link.close()
            }
        }
        listener.start(queue: .global())
        let client = client(port), lock = NSLock(); var reports: [String] = [], fail = true
        client.report = { text in
            lock.lock(); defer { lock.unlock() }
            reports.append(text.text); if fail { throw VitalsError("offline") }
        }
        tasks.append(Task { await client.run() })
        try await Task.sleep(nanoseconds: 3_000_000_000)
        lock.lock(); let failed = reports.count; fail = false; lock.unlock()
        XCTAssertGreaterThan(failed, 0); XCTAssertLessThan(failed, 6)
        try await eventually("reports the refusal") { readText(self.directory.appendingPathComponent("problem")) == "Update both." }
        lock.lock(); let count = reports.count; lock.unlock()
        try await Task.sleep(nanoseconds: 2_000_000_000)
        lock.lock(); XCTAssertEqual(reports.count, count); lock.unlock()
    }
    func testRepliesGoWhereTheCommandWasSent() async throws {
        let store = Machines(try Database(directory.appendingPathComponent("main/herd.db"))), now = Date().timeIntervalSince1970
        try store.contact("a", name: "laptop", now: now); try store.set("a", state: .allowed)
        let loop = try BotLoop(transport: telegram(), offsetFile: directory.appendingPathComponent("offset"),
                               route: { try store.route($0, topic: $1, own: 5, name: "mini", update: $2, received: $3) },
                               home: { $0.inTopic(5) }) { command, _ in BotReply(text: "ran \(command.name)") }
        try await loop.process(JSONDecoder().decode([BotUpdate].self, from: Data("""
        [{"update_id":1,"message":{"chat":{"id":42},"text":"/swap"}},
         {"update_id":2,"callback_query":{"id":"a","data":"/on here /run_update","message":{"chat":{"id":42}}}},
         {"update_id":3,"message":{"chat":{"id":42},"message_thread_id":5,"text":"/cpu"}}]
        """.utf8)))
        let messages = sent.filter { $0.0 == "sendMessage" }.map { ($0.1["text"] as? String ?? "", $0.1["message_thread_id"] as? Int) }
        XCTAssertEqual(messages.map(\.0), ["<b>mini</b>: ran swap", "ran run_update", "Sent to mini. The answer appears in its topic.", "ran cpu"].map { $0.replacingOccurrences(of: "Sent to mini", with: "Sent to <b>mini</b>") })
        XCTAssertEqual(messages.map(\.1), [nil, 5, nil, 5])
    }
    func testClientAnswersInTheMainChatWhenAskedThere() async throws {
        let port = UInt16.random(in: 20000...40000), server = try server(port), store = server.machines, now = Date().timeIntervalSince1970
        try store.contact("nLAPTOP", name: "laptop", now: now); try store.set("nLAPTOP", state: .allowed)
        _ = try store.route("/swap", topic: nil, own: nil, name: "mini", update: 1, received: Date())
        let client = client(port); tasks.append(Task { await client.run() })
        let sender = telegram(); TopicFile(paths).attach(to: sender, machine: "laptop")
        let loop = try BotLoop(transport: LinkedTransport(telegram: sender, client: client), offsetFile: directory.appendingPathComponent("link_offset")) { _, _ in BotReply(text: "1 GiB") }
        try await loop.poll()
        XCTAssertEqual(TopicFile(paths).current, 101)
        XCTAssertEqual(texts().last, "<b>laptop</b>: 1 GiB")
        XCTAssertNil(sent.last { $0.0 == "sendMessage" }?.1["message_thread_id"])
    }
    func testGatewayGetsItsOwnTopicOnceAMacHasJoined() async throws {
        let server = try server(UInt16.random(in: 20000...40000)), topic = TopicFile(paths)
        try server.machines.contact("a", name: "laptop", now: 1)
        try await server.createOwnTopic("mini", topic)
        XCTAssertNil(topic.current)
        try server.machines.set("a", state: .allowed)
        try await server.createOwnTopic("mini", topic); try await server.createOwnTopic("mini", topic)
        XCTAssertEqual(topic.current, 101)
        XCTAssertEqual(texts().count, 1); XCTAssertTrue(texts()[0].contains("<b>mini</b> is the gateway"))
        // A job on the gateway found that the topic was deleted.
        missingTopic = 101
        let job = telegram(); topic.attach(to: job)
        try await job.send("alert")
        XCTAssertEqual(texts().last, "alert")
        try await server.createOwnTopic("mini", topic)
        XCTAssertEqual(topic.current, 102)
    }
    func testButtonsNeverMoveToTheMainChat() async throws {
        let sender = telegram(); try TopicFile(paths).save(101); TopicFile(paths).attach(to: sender, machine: "laptop")
        missingTopic = 101
        let picker = BotReply(text: "End which session?", buttons: [[.init(text: "x", data: "/kill_session claude/x")]])
        try await sender.send(picker); try await sender.send(picker)
        XCTAssertEqual(sent.count, 2)
        XCTAssertTrue(sent.allSatisfy { $0.1["reply_markup"] == nil })
        XCTAssertTrue(texts().allSatisfy { $0.hasPrefix("<b>laptop</b>: End which session?") })
    }
    func testOwnSleepDoesNotMakeOthersIdle() async throws {
        let server = try server(UInt16.random(in: 20000...40000)), store = server.machines, start = Date().timeIntervalSince1970
        try store.contact("a", name: "laptop", now: start); try store.set("a", state: .allowed); try store.set("a", announced: "connected")
        let woke = Date(timeIntervalSince1970: start + 5000)
        server.checked(running: true, woke); try await server.announce(woke)
        XCTAssertEqual(texts(), [])
        for second in stride(from: 5.0, through: 605, by: 5) { server.checked(running: true, woke.addingTimeInterval(second)) }
        try await server.announce(woke.addingTimeInterval(605))
        XCTAssertEqual(texts().count, 1)
    }
    func testIdleAndReturnAreAnnouncedOnce() async throws {
        let server = try server(UInt16.random(in: 20000...40000)), store = server.machines, start = Date().timeIntervalSince1970
        func at(_ seconds: Double) async throws { try await server.announce(Date(timeIntervalSince1970: start + seconds)) }
        try store.contact("a", name: "laptop", now: start); try store.set("a", state: .allowed)
        try await at(1); try await at(2)
        XCTAssertEqual(texts(), ["👋 <b>laptop</b> joined"])
        try await at(590); XCTAssertEqual(texts().count, 1)
        try await at(700); try await at(800); XCTAssertEqual(texts().count, 2)
        // A brief contact is not a return.
        try store.contact("a", name: "laptop", now: start + 900); try await at(901); XCTAssertEqual(texts().count, 2)
        for second in stride(from: 930.0, through: 1050, by: 30) { try store.contact("a", name: "laptop", now: start + second) }
        try await at(1051); try await at(1052)
        XCTAssertEqual(texts().last, "🟢 <b>laptop</b> is connected again"); XCTAssertEqual(texts().count, 3)
        XCTAssertTrue(sent.allSatisfy { $0.1["disable_notification"] as? Bool == true })
    }
    func testIdleAndReturnGoToTheMacsTopic() async throws {
        let server = try server(UInt16.random(in: 20000...40000)), store = server.machines, start = Date().timeIntervalSince1970
        func at(_ seconds: Double) async throws { try await server.announce(Date(timeIntervalSince1970: start + seconds)) }
        try store.contact("a", name: "laptop", now: start); try store.set("a", state: .allowed); try store.set("a", topic: 7)
        try await at(1); try await at(700)
        for second in stride(from: 900.0, through: 1050, by: 30) { try store.contact("a", name: "laptop", now: start + second) }
        try await at(1051)
        XCTAssertEqual(texts().count, 3)
        XCTAssertEqual(sent.map { $0.1["message_thread_id"] as? Int64 }, [nil, 7, 7], "joining is for the main chat")
        XCTAssertTrue(sent.allSatisfy { $0.1["disable_notification"] as? Bool == true })
        // A deleted topic does not lose the message.
        missingTopic = 7
        try await at(1800)
        XCTAssertEqual(texts().count, 4); XCTAssertTrue(texts()[3].contains("is idle"))
        XCTAssertNil(sent[3].1["message_thread_id"])
    }
}
#endif
