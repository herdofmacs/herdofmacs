import XCTest
@testable import HerdOfMacsCore
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

extension TemporaryTest {
    func healthyRunner() -> RecordingRunner {
        let runner = RecordingRunner()
        runner.respond = { invocation in
            let output: String
            switch ([invocation.executable] + invocation.arguments).joined(separator: " ") {
            case "sudo -n /usr/bin/powermetrics --samplers thermal,cpu_power,gpu_power -n 1 -i 1000":
                output = "Current pressure level: Nominal\nCPU Power: 1000 mW\nGPU Power: 200 mW\nCombined Power (CPU + GPU + ANE): 1200 mW\nE-Cluster HW active frequency: 1000 MHz\nP-Cluster HW active frequency: 2000 MHz\nE-Cluster idle residency: 70.0%\nP-Cluster idle residency: 80.0%"
            case "top -l 2 -s 1 -n 5":
                output = """
                Processes: 710 total
                CPU usage: 1.0% user, 1.0% sys, 98.0% idle
                Processes: 715 total
                CPU usage: 10.0% user, 5.0% sys, 85.0% idle
                PID COMMAND
                1 init
                """
            case "sysctl -n hw.memsize": output = "34359738368"
            case "vm_stat": output = "Pages free: 1000.\nPages active: 2000.\nPages stored in compressor: 100."
            case "sysctl -n vm.swapusage": output = "total = 1024.00M used = 100.00M free = 924.00M"
            case "diskutil info -plist disk0": output = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>SMARTStatus</key><string>Verified</string></dict></plist>"
            case "sysctl -n hw.ncpu": output = "8"
            case "sysctl -n vm.loadavg": output = "{ 0.5 0.4 0.3 }"
            case "pmset -g therm": output = "No thermal warning level has been recorded"
            case "pmset -g batt": output = "Now drawing from 'AC Power'"
            case "uptime": output = "up 10 days"
            default: return ProcessResult(status: 1, output: "unavailable")
            }
            return ProcessResult(status: 0, output: output)
        }
        return runner
    }
}

final class HealthTests: TemporaryTest {
    func testHealthyCollectionPreservesDatabaseFields() throws {
        let collector = HealthCollector(runner: healthyRunner(), settings: try Settings.parse("{}"), sensor: { try TemperatureSample(sensors: ["tdie1": 42]) })
        let report = collector.collect()
        XCTAssertEqual(report.status, "HEALTHY", report.text)
        XCTAssertEqual(report.values["combined_power_mw"], .number(1200))
        XCTAssertEqual(report.values["cpu_idle_pct"], .number(85))
        XCTAssertEqual(report.values["cpu_user_pct"], .number(10))
        XCTAssertEqual(report.values["cpu_sys_pct"], .number(5))
        XCTAssertEqual(report.values["e_cluster_idle_pct"], .number(70))
        XCTAssertEqual(report.values["p_cluster_freq_mhz"], .number(2000))
        XCTAssertEqual(report.values["memory_total_gb"], .number(32))
        XCTAssertEqual(report.values["memory_free_pages"], .number(1000))
        XCTAssertEqual(report.values["load_avg_1"], .number(0.5))
        XCTAssertEqual(report.values["power_source"], .text("AC"))
        XCTAssertEqual(report.values["issues"], .null)
        XCTAssertEqual(report.values["battery_pct"], .null)
        XCTAssertEqual(report.values.count, 30)
    }
    func testCoreActivityOverridesIdleClusterSummariesAndWeightsActiveFrequency() throws {
        let runner = RecordingRunner(), base = healthyRunner()
        runner.respond = { call in
            guard call.arguments.contains("/usr/bin/powermetrics") else { return try base.respond(call) }
            return ProcessResult(status: 0, output: """
                Current pressure level: Nominal
                E-Cluster HW active frequency: 0 MHz
                E-Cluster idle residency: 100.00%
                CPU 0 frequency: 1000 MHz
                CPU 0 active residency: 30.00% (900 MHz: 0%)
                CPU 0 idle residency: 70.00%
                CPU 1 frequency: 2000 MHz
                CPU 1 idle residency: 90.00%
                P-Cluster HW active frequency: 0 MHz
                P-Cluster idle residency: 100.00%
                CPU 6 frequency: 0 MHz
                CPU 6 idle residency: 100.00%
                CPU 7 frequency: 4000 MHz
                CPU 7 idle residency: 99.50%
                """)
        }
        let report = HealthCollector(runner: runner, settings: try Settings.parse("{}"),
                                     sensor: { try TemperatureSample(sensors: ["tdie": 32]) }).collect()
        XCTAssertEqual(report.values["e_cluster_idle_pct"], .number(80))
        XCTAssertEqual(report.values["e_cluster_freq_mhz"], .number(1250))
        XCTAssertEqual(report.values["p_cluster_idle_pct"], .number(99.75))
        XCTAssertEqual(report.values["p_cluster_freq_mhz"], .number(4000))
        let idle = HealthCollector.coreActivity("E-Cluster Online: 100%\nCPU 0 frequency: 1200 MHz\nCPU 0 idle residency: 100.00%")
        XCTAssertEqual(idle["e_cluster_freq_mhz"], .number(0))
        XCTAssertEqual(idle["e_cluster_idle_pct"], .number(100))
    }
    func testPowerSettingsWarnWhenTheyDrift() throws {
        let settings = try Settings.parse("features: {prevent_sleep: true, restart_after_power_loss: true}")
        for (pmset, warnings) in [(" sleep                0\n autorestart          1\n", 0), (" sleep                1\n autorestart          0\n", 2)] {
            let base = healthyRunner()
            let runner = RecordingRunner()
            runner.respond = { invocation in
                invocation.executable == "pmset" && invocation.arguments == ["-g"] ? ProcessResult(status: 0, output: pmset) : try base.respond(invocation)
            }
            let report = HealthCollector(runner: runner, settings: settings, sensor: { try TemperatureSample(sensors: ["tdie": 42]) }).collect()
            let power = report.warnings.filter { $0.contains("System sleep") || $0.contains("Restart after power loss") }
            XCTAssertEqual(power.count, warnings, "\(report.warnings)")
        }
    }
    func testAReadingThatFailsTwiceInARowIsAProblem() async throws {
        let base = healthyRunner(), runner = RecordingRunner(), messenger = RecordingMessenger()
        var result: ProcessResult? = ProcessResult(status: 143, output: "secret output", timedOut: true)
        runner.respond = { call in
            guard call.arguments.contains("/usr/bin/powermetrics") else { return try base.respond(call) }
            if let result { return result }
            throw VitalsError("offline")
        }
        let check = HealthCheck(paths: paths, collector: HealthCollector(runner: runner, settings: try Settings.parse("{}"),
                                                                         sensor: { try TemperatureSample(sensors: ["tdie": 42]) }), messenger: messenger)
        let start = 100000.0
        func run(_ seconds: Double) async throws -> HealthReport { try await check.run(now: Date(timeIntervalSince1970: start + seconds)) }
        let first = try await run(0)
        XCTAssertEqual(first.status, "HEALTHY")
        XCTAssertEqual(first.issues, ["🟡 Thermal pressure · unavailable · powermetrics took more than 20s · degraded if the next check fails too"])
        XCTAssertFalse(first.text.contains("secret output"))
        XCTAssertTrue(messenger.messages.last!.contains("🟡 Thermal pressure · unavailable just now"), messenger.messages.last!)
        result = ProcessResult(status: 1, output: "")
        let second = try await run(60)
        XCTAssertEqual(second.status, "DEGRADED")
        XCTAssertEqual(second.issues, ["🟠 Thermal pressure · unavailable · powermetrics exited with 1"])
        XCTAssertTrue(messenger.messages.last!.contains("🟠 Thermal pressure · unavailable for 1m · powermetrics exited with 1"), messenger.messages.last!)
        result = nil
        let third = try await run(120)
        XCTAssertEqual(third.issues, ["🟠 Thermal pressure · unavailable · powermetrics did not start"])
        let afterSleep = try await run(120 + 3600)
        XCTAssertEqual(afterSleep.status, "HEALTHY", "a check from before a sleep is not the one before")
        runner.respond = base.respond
        let recovered = try await run(120 + 3660)
        XCTAssertEqual(recovered.issues, [])
    }
    func testMissingTelemetryIsNotHealthy() throws {
        let runner = RecordingRunner(); runner.respond = { _ in throw VitalsError("offline") }
        let collector = HealthCollector(runner: runner, settings: try Settings.parse("features: {prevent_sleep: true}"), sensor: { throw VitalsError("no sensors") })
        var previous = collector.collect(now: Date(timeIntervalSince1970: 100000)).values
        previous["epoch"] = .number(100000)
        let report = collector.collect(now: Date(timeIntervalSince1970: 100060), previous: previous)
        XCTAssertEqual(report.status, "DEGRADED")
        XCTAssertEqual(report.values["cpu_idle_pct"], .null)
        XCTAssertEqual(report.warnings.count, Set(report.warnings).count)
        XCTAssertTrue(report.warnings.contains("Power settings · unavailable · pmset did not start"), "\(report.warnings)")
        XCTAssertTrue(report.notices.isEmpty)
    }
    func testSwapThresholdsUseBinaryUnits() throws {
        let full = "normal: below 16, critical because only 10.00 GiB of disk is free"
        for (mib, disk, config, status, reason) in [
            (16383, 500.0, "{}", "HEALTHY", ""),
            (16384, 500, "{}", "DEGRADED", "🟠 Swap · 16.00 GiB · normal: below 16, critical from 32"),
            (32768, 500, "{}", "CRITICAL", "🔴 Swap · 32.00 GiB · normal: below 16, critical from 32"),
            (18432, 10, "{}", "CRITICAL", "🔴 Swap · 18.00 GiB · \(full)"),
            (4096, 10, "{}", "HEALTHY", ""),
            (4096, 500, "swap: {degraded_gib: 2.5}", "DEGRADED", "🟠 Swap · 4.00 GiB · normal: below 2.5, critical from 5")
        ] {
            let base = healthyRunner(), runner = RecordingRunner()
            runner.respond = { call in
                if call.arguments.last == "vm.swapusage" { return ProcessResult(status: 0, output: "used = \(mib)M") }
                return try base.respond(call)
            }
            var collector = HealthCollector(runner: runner, settings: try Settings.parse(config),
                                            sensor: { try TemperatureSample(sensors: ["tdie": 42]) })
            collector.diskFree = { disk }
            let report = collector.collect()
            XCTAssertEqual(report.status, status)
            XCTAssertEqual(report.issues, reason.isEmpty ? [] : [reason])
        }
    }
    func testBatteryIsAProblemOnlyWhenLittleTimeIsLeft() throws {
        for (state, status, percent, minutes) in [
            ("65%; discharging; 3:20 remaining", "HEALTHY", SQLValue.number(65), SQLValue.number(200)),
            ("30%; discharging; 1:00 remaining", "HEALTHY", .number(30), .number(60)),
            ("29%; discharging; 0:59 remaining", "DEGRADED", .number(29), .number(59)),
            ("15%; discharging; 0:30 remaining", "DEGRADED", .number(15), .number(30)),
            ("12%; discharging; 0:29 remaining", "CRITICAL", .number(12), .number(29)),
            ("90%; discharging; (no estimate)", "HEALTHY", .number(90), .null)
        ] {
            let base = healthyRunner(), runner = RecordingRunner()
            runner.respond = { call in
                guard call.arguments == ["-g", "batt"] else { return try base.respond(call) }
                return ProcessResult(status: 0, output: "Now drawing from 'Battery Power'\n -InternalBattery-0 (id=22085731)\t\(state) present: true")
            }
            let report = HealthCollector(runner: runner, settings: try Settings.parse("{}"),
                                         sensor: { try TemperatureSample(sensors: ["tdie": 42]) }).collect()
            XCTAssertEqual(report.status, status, state)
            XCTAssertEqual(report.values["battery_pct"], percent, state)
            XCTAssertEqual(report.values["battery_minutes"], minutes, state)
            if status == "CRITICAL" { XCTAssertEqual(report.issues, ["🔴 Battery · 29m left (12%) · normal: 1h or more, critical under 30m"]) }
        }
    }
    func testSustainedWorkMakesTheMacBusyAndNotDegraded() throws {
        for (load, idle, status) in [("751 200 7", 5.0, "HEALTHY"), ("751 200 97", 70, "HEALTHY"), ("9 9 8", 10, "BUSY"), ("9 9 8", 11, "HEALTHY")] {
            let base = healthyRunner(), runner = RecordingRunner()
            runner.respond = { call in
                if call.arguments.last == "vm.loadavg" { return ProcessResult(status: 0, output: "{ \(load) }") }
                if call.executable == "top" { return ProcessResult(status: 0, output: "Processes: 1\nCPU usage: 1.0% user, 1.0% sys, \(idle)% idle") }
                return try base.respond(call)
            }
            let report = HealthCollector(runner: runner, settings: try Settings.parse("{}"),
                                         sensor: { try TemperatureSample(sensors: ["tdie": 42]) }).collect()
            XCTAssertEqual(report.status, status, "\(load) \(idle)")
            if status == "BUSY" {
                XCTAssertEqual(report.logLevel, .INFO)
                XCTAssertEqual(report.issues, ["🔵 CPU · 90.00% busy, 15-minute load 8.00 · normal: below 90% or load below 8"])
            }
        }
    }
    func testOneHotSensorIsHealthyUntil95InTwoChecksAndTheAverageWarnsFrom85() throws {
        func report(_ sensors: [String: Double], last: Double? = nil) throws -> HealthReport {
            HealthCollector(runner: healthyRunner(), settings: try Settings.parse("{}"),
                            sensor: { try TemperatureSample(sensors: sensors) }).collect(hottest: last.map { [.chip: $0] } ?? [:])
        }
        let spot = try report(["tdie1": 94.9, "tdie2": 40])
        XCTAssertEqual(spot.status, "HEALTHY", spot.text)
        let average = try report(["tdie1": 90, "tdie2": 80])
        XCTAssertEqual(average.warnings, ["Chip average temperature · 85 °C · normal: below 85"])
        for last in [nil, 94.9] { XCTAssertEqual(try report(["tdie1": 95, "tdie2": 40], last: last).status, "HEALTHY") }
        XCTAssertEqual(try report(["tdie1": 95, "tdie2": 40], last: 95).critical, ["Chip temperature · 95 °C · normal: below 95"])
        XCTAssertEqual(try report(["tdie1": 95, "tdie2": 80]).warnings, ["Chip average temperature · 87 °C · normal: below 85"])
    }
    func testABusyMacSendsNoAlertAndOneMessageAfterSixHours() async throws {
        let messenger = RecordingMessenger(), base = healthyRunner(), runner = RecordingRunner()
        var idle = 50, listing = Result<String, Error>.success(" 98.5 stuck helper\n  3.0 other\n")
        runner.respond = { call in
            if call.arguments.last == "vm.loadavg" { return ProcessResult(status: 0, output: "{ 9 9 8 }") }
            if call.executable == "top" { return ProcessResult(status: 0, output: "CPU usage: 1.0% user, 1.0% sys, \(idle)% idle") }
            if call.executable == "ps", call.arguments.contains("-r") { return ProcessResult(status: 0, output: try listing.get()) }
            return try base.respond(call)
        }
        let collector = HealthCollector(runner: runner, settings: try Settings.parse("{}"), sensor: { try TemperatureSample(sensors: ["tdie": 42]) })
        var clock = 200000.0
        /// Checks every 4 minutes. Returns the messages about long work.
        func run(minutes: Int) async throws -> [String] {
            let before = messenger.messages.count
            for _ in 0..<minutes / 4 {
                clock += 240
                _ = try await HealthCheck(paths: paths, collector: collector, messenger: messenger).run(now: Date(timeIntervalSince1970: clock))
            }
            return messenger.messages.dropFirst(before).filter { $0.contains("has been busy") }
        }
        _ = try await run(minutes: 4)
        let heartbeat = messenger.messages.count
        idle = 5
        var long = try await run(minutes: 352)
        XCTAssertEqual(messenger.messages.count, heartbeat, "Getting busy is no alert")
        long = try await run(minutes: 120)
        XCTAssertEqual(long.count, 1, "\(messenger.messages)")
        XCTAssertTrue(long[0].contains("busy for 6h") && long[0].contains("stuck helper, 98.5% of one core"), long[0])
        long = try await run(minutes: 1500)
        XCTAssertEqual(long, [], "Once, also after a day")
        idle = 50; _ = try await run(minutes: 12)
        idle = 5; listing = .failure(VitalsError("ps failed"))
        long = try await run(minutes: 372)
        XCTAssertEqual(long.count, 1, "A new busy period counts again")
        XCTAssertTrue(long[0].contains("ps failed"), long[0])
    }
    func testALockedKeyAloneRepeatsHourlyAndWithAnotherProblemEveryFiveMinutes() async throws {
        let messenger = RecordingMessenger()
        var collector = HealthCollector(runner: healthyRunner(), settings: try Settings.parse("{}"), sensor: { try TemperatureSample(sensors: ["tdie": 42]) })
        collector.telegramProblem = { "GPG key is locked or missing · unlock: herd unlock credentials" }
        func sent(at second: Double) async throws -> Int {
            _ = try await HealthCheck(paths: paths, collector: collector, messenger: messenger).run(now: Date(timeIntervalSince1970: 200000 + second))
            return messenger.messages.count
        }
        let first = try await sent(at: 0), confirmed = try await sent(at: 60)
        XCTAssertEqual(confirmed, first + 1)
        XCTAssertTrue(messenger.messages.last!.contains("herd unlock credentials"), messenger.messages.last!)
        for minute in stride(from: 5.0, through: 60, by: 5) { let count = try await sent(at: minute * 60); XCTAssertEqual(count, confirmed, "\(minute)") }
        let hourly = try await sent(at: 3660)
        XCTAssertEqual(hourly, confirmed + 1)
        collector.sensor = { try TemperatureSample(sensors: ["tdie1": 90, "tdie2": 80]) }
        let second = try await sent(at: 3960), third = try await sent(at: 4260)
        XCTAssertEqual([second, third], [hourly + 1, hourly + 2])
    }
    func testCriticalTemperatureAndHeartbeatCadence() async throws {
        let messenger = RecordingMessenger()
        let collector = HealthCollector(runner: healthyRunner(), settings: try Settings.parse("machine_name: Mac Mini"), sensor: { try TemperatureSample(sensors: ["tdie": 42]) })
        let check = HealthCheck(paths: paths, collector: collector, messenger: messenger)
        _ = try await check.run(now: Date(timeIntervalSince1970: 100000))
        _ = try await check.run(now: Date(timeIntervalSince1970: 100060))
        _ = try await check.run(now: Date(timeIntervalSince1970: 121600))
        XCTAssertEqual(messenger.messages.count, 2)
        var hot = collector
        hot.sensor = { try TemperatureSample(sensors: ["tdie1": 95, "tdie2": 40]) }
        _ = try await HealthCheck(paths: paths, collector: hot, messenger: messenger).run(now: Date(timeIntervalSince1970: 121601))
        XCTAssertEqual(messenger.messages.count, 2, "one hot check is not a problem yet")
        _ = try await HealthCheck(paths: paths, collector: hot, messenger: messenger).run(now: Date(timeIntervalSince1970: 121661))
        XCTAssertEqual(messenger.messages.count, 3)
        XCTAssertTrue(messenger.messages.last!.contains("CRITICAL"))
        XCTAssertTrue(messenger.messages.last!.contains("🔴 Chip temperature · 95 °C just now · normal: below 95"), messenger.messages.last!)
        _ = try await HealthCheck(paths: paths, collector: hot, messenger: messenger).run(now: Date(timeIntervalSince1970: 121721))
        XCTAssertEqual(messenger.messages.count, 3)
        _ = try await HealthCheck(paths: paths, collector: hot, messenger: messenger).run(now: Date(timeIntervalSince1970: 121961))
        XCTAssertEqual(messenger.messages.count, 4, "unhealthy repeats every five minutes")
        XCTAssertTrue(messenger.messages.last!.contains("95 °C for 5m · normal"), messenger.messages.last!)
        XCTAssertTrue(messenger.messages.last!.hasPrefix("🔴 Mac Mini · CRITICAL\n\(stamp(Date(timeIntervalSince1970: 121961)))\n\n🔴 "), messenger.messages.last!)
        _ = try await check.run(now: Date(timeIntervalSince1970: 122261))
        XCTAssertEqual(messenger.messages.count, 5, "recovery is reported at once")
        XCTAssertEqual(messenger.messages.last, "🟢 Mac Mini · HEALTHY\n\(stamp(Date(timeIntervalSince1970: 122261)))")
        _ = try await check.run(now: Date(timeIntervalSince1970: 122561))
        _ = try await check.run(now: Date(timeIntervalSince1970: 122261 + 21599))
        XCTAssertEqual(messenger.messages.count, 5, "healthy heartbeat waits 6h from recovery")
        XCTAssertEqual(try Database(paths.database).query("SELECT count(*) AS n FROM health_checks")[0]["n"], .number(10))
    }
}

/// URLSession hands URLProtocol the body as a stream.
func body(_ request: URLRequest) -> String {
    if let data = request.httpBody { return String(decoding: data, as: UTF8.self) }
    guard let stream = request.httpBodyStream else { return "" }
    stream.open(); defer { stream.close() }
    var buffer = [UInt8](repeating: 0, count: 1024)
    let count = stream.read(&buffer, maxLength: buffer.count)
    return String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
}

final class TelegramURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, data) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
final class TelegramHTTPTests: XCTestCase {
    func client() -> Telegram {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [TelegramURLProtocol.self]
        return Telegram(Credentials(token: "123:TEST", chatID: "42"), session: URLSession(configuration: config))
    }
    override func tearDown() { TelegramURLProtocol.handler = nil }
    func testMacNamesAreBoldAndEscaped() async throws {
        XCTAssertEqual(BotReply(naming: "R&D", "⏸️ R&D bot is <pausing>").blocks.map(\.html), ["⏸️ <b>R&amp;D</b> bot is &lt;pausing&gt;"])
        var bodies: [[String: Any]] = [], code = 200
        TelegramURLProtocol.handler = { request in
            let fields = try! JSONSerialization.jsonObject(with: Data(body(request).utf8)) as! [String: Any]
            bodies.append(fields)
            return (fields["parse_mode"] == nil ? 200 : code, Data("{\"ok\":true}".utf8))
        }
        let telegram = client(), reply = BotReply(naming: "Mini", "Mini wants to join", buttons: [[.init(text: "Allow", data: "/allow_machine a")]])
        try await telegram.send(reply)
        code = 400
        try await telegram.send(reply)
        XCTAssertEqual(bodies.map { $0["text"] as? String }, ["<b>Mini</b> wants to join", "<b>Mini</b> wants to join", "Mini wants to join"])
        XCTAssertTrue(bodies.allSatisfy { $0["reply_markup"] != nil })
        code = 200; bodies = []; telegram.machine = "Mini"
        try await telegram.send("a < b"); try await telegram.send("Mini: done")
        XCTAssertEqual(bodies.map { $0["text"] as? String }, ["<b>Mini</b>: a &lt; b", "<b>Mini</b>: done"])
    }
    func testReportsUseStandardFormattedMessagesAndFallBackOnlyOnRejection() async throws {
        let table = ReportBlock.table([["Machine", "CPU %"], ["Mac <Mini> & Co", "12.34"]])
        let title = ReportBlock.formatted([.bold("OK"), .text(" · <a>"), .italic(" now")])
        let reply = BotReply(text: "plain", blocks: [title, table])
        var calls: [String] = [], bodies: [[String: Any]] = []
        var code = 200
        TelegramURLProtocol.handler = { request in
            calls.append(request.url!.lastPathComponent)
            let fields = try! JSONSerialization.jsonObject(with: Data(body(request).utf8)) as! [String: Any]
            bodies.append(fields)
            return (fields["parse_mode"] == nil ? 200 : code, Data("{\"ok\":true}".utf8))
        }
        let telegram = client()
        try await telegram.send(reply)
        // Some clients show "Unsupported message" for sendRichMessage.
        XCTAssertEqual(calls, ["sendMessage"])
        XCTAssertEqual(bodies[0]["parse_mode"] as? String, "HTML")
        XCTAssertEqual(bodies[0]["text"] as? String, """
            <b>OK</b> · &lt;a&gt;<i> now</i>

            <pre>Machine          CPU %
            Mac &lt;Mini&gt; &amp; Co  12.34</pre>
            """)
        calls = []; bodies = []; code = 400
        try await telegram.send(reply)
        XCTAssertEqual(calls, ["sendMessage", "sendMessage"])
        XCTAssertEqual(bodies.last?["text"] as? String, "plain")
        calls = []; code = 500
        do { try await telegram.send(reply); XCTFail() } catch {}
        XCTAssertEqual(calls, ["sendMessage"])
    }
    func testWideTablesTurnSidewaysInTelegramOnlyWhenNarrower() {
        let wide = ReportBlock.table([["Window", "Active GiB", "Swap MiB"], ["Now", "1.00", "2.00"]])
        XCTAssertEqual(wide.html, "<pre>Window      Now\nActive GiB  1.00\nSwap MiB    2.00</pre>")
        XCTAssertEqual(wide.plain, "Window  Active GiB  Swap MiB\nNow     1.00        2.00")
    }
    func testMessagesUseJSONWithoutMarkdownAndSplitUnicode() async throws {
        var requests: [URLRequest] = []
        TelegramURLProtocol.handler = { request in requests.append(request); return (200, Data("{\"ok\":true}".utf8)) }
        let telegram = client()
        try await telegram.send(String(repeating: "😀", count: 3000))
        XCTAssertEqual(requests.count, 2)
        for request in requests {
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.path.hasSuffix("/sendMessage"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        }
        let multiline = "\n" + String(repeating: "a", count: 3999) + "\nline\n\nend"
        XCTAssertEqual(Telegram.chunks(multiline).joined(), multiline)
    }
    func testAPIErrorDoesNotExposeToken() async throws {
        TelegramURLProtocol.handler = { _ in (401, Data("{\"ok\":false}".utf8)) }
        do { try await client().send("test"); XCTFail() }
        catch { XCTAssertFalse(String(describing: error).contains("123:TEST")); XCTAssertTrue(String(describing: error).contains("401")) }
    }
    func testPollDecodesNumericChatAndOffset() async throws {
        TelegramURLProtocol.handler = { _ in (200, Data("{\"ok\":true,\"result\":[{\"update_id\":9,\"message\":{\"chat\":{\"id\":-1000000000001},\"text\":\"/help\"}}]}".utf8)) }
        let updates = try await client().poll(offset: 8)
        XCTAssertEqual(updates.first?.message?.chat.id, -1000000000001)
        XCTAssertEqual(updates.first?.update_id, 9)
    }
}

final class NtfyTests: TemporaryTest {
    let start = Date(timeIntervalSince1970: 100000)
    let messenger = RecordingMessenger()
    var requests: [URLRequest] = []
    var stateFile: URL { paths.data.appendingPathComponent("last_ntfy_push") }

    override func tearDownWithError() throws { TelegramURLProtocol.handler = nil; try super.tearDownWithError() }
    func respond(_ handler: @escaping () throws -> Int) {
        TelegramURLProtocol.handler = { [unowned self] in requests.append($0); return (try handler(), Data()) }
    }
    func run(after seconds: Double = 0, config: String = "ntfy: {topic: test-topic}", notify: Bool = true) async throws {
        let collector = HealthCollector(runner: healthyRunner(), settings: try Settings.parse(config),
                                        sensor: { try TemperatureSample(sensors: ["tdie1": 42.26]) })
        let session = URLSessionConfiguration.ephemeral
        session.protocolClasses = [TelegramURLProtocol.self]
        _ = try await HealthCheck(paths: paths, collector: collector, messenger: messenger, ntfySession: URLSession(configuration: session))
            .run(notify: notify, now: start.addingTimeInterval(seconds))
    }
    func testRequestHasExactBodyAndNoMetadata() async throws {
        respond { 200 }
        try await run()
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://ntfy.sh/test-topic")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.timeoutInterval, 10)
        XCTAssertEqual(body(request), #"{"t":100000,"temp":42.3,"cpu":15.0}"#)
        for header in ["Title", "Tags", "X-Title", "X-Tags"] { XCTAssertNil(request.value(forHTTPHeaderField: header)) }
        XCTAssertEqual(readText(stateFile), "100000\n")
    }
    func testMissingValuesAreNull() {
        XCTAssertEqual(Ntfy.body(["cpu_idle_pct": .null], now: start), #"{"t":100000,"temp":null,"cpu":null}"#)
        XCTAssertEqual(Ntfy.body(["cpu_die_temp_max": .number(30), "cpu_idle_pct": .null], now: start), #"{"t":100000,"temp":30.0,"cpu":null}"#)
        XCTAssertEqual(Ntfy.body(["cpu_idle_pct": .number(100)], now: start), #"{"t":100000,"temp":null,"cpu":0.0}"#)
    }
    func testCadenceAllowsJitterWithoutDrift() async throws {
        respond { 200 }
        for (seconds, count) in [(0.0, 1), (60, 1), (540, 1), (569, 1), (599, 2), (1168, 2), (1199, 3), (1799, 4), (1000, 5)] {
            try await run(after: seconds)
            XCTAssertEqual(requests.count, count, "at \(seconds) s")
        }
    }
    func testFailedPushKeepsAlertAndStateAndRetries() async throws {
        for failure in [{ 500 }, { throw URLError(.timedOut) }] as [() throws -> Int] {
            try? FileManager.default.removeItem(at: paths.data)
            requests = []; messenger.messages = []
            respond { 200 }
            try await run()
            respond(failure)
            try await run(after: 21600)
            XCTAssertEqual(messenger.messages.count, 2, "the heartbeat still goes out")
            XCTAssertEqual(readText(stateFile), "100000\n")
            XCTAssertEqual(try Database(paths.database).query("SELECT count(*) AS n FROM health_checks")[0]["n"], .number(2))
            respond { 200 }
            try await run(after: 21660)
            XCTAssertEqual(requests.count, 3, "the next run retries")
            XCTAssertEqual(readText(stateFile), "121660\n")
        }
    }
    func testErrorsDoNotExposeTopic() async throws {
        for failure in [{ 500 }, { throw URLError(.timedOut, userInfo: [NSURLErrorFailingURLStringErrorKey: "https://ntfy.sh/test-topic"]) }] as [() throws -> Int] {
            respond(failure)
            let session = URLSessionConfiguration.ephemeral
            session.protocolClasses = [TelegramURLProtocol.self]
            let ntfy = Ntfy(topic: "test-topic", stateFile: stateFile, session: URLSession(configuration: session))
            do { try await ntfy.pushIfDue([:], now: start); XCTFail() }
            catch { XCTAssertFalse(String(describing: error).contains("test-topic")) }
        }
    }
    func testNoRequestWhenOffOrSilenced() async throws {
        respond { 200 }
        try await run(config: "{}")
        XCTAssertTrue(Application.skipsNotifications(["--no-notify"], environment: [:]))
        XCTAssertTrue(Application.skipsNotifications([], environment: ["SKIP_TELEGRAM": "1"]))
        XCTAssertFalse(Application.skipsNotifications([], environment: [:]))
        for (args, environment) in [(["--no-notify"], [:]), ([], ["SKIP_TELEGRAM": "1"])] as [([String], [String: String])] {
            try await run(notify: !Application.skipsNotifications(args, environment: environment))
        }
        XCTAssertTrue(requests.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stateFile.path))
    }
}
