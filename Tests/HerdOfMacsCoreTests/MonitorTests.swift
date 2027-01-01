import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import HerdOfMacsCore

final class MonitorTests: TemporaryTest {
    private let now = Date(timeIntervalSince1970: 1_800_000_030)

    func testSamplesBecomeOneRowAMinuteWithMeanAndPeak() throws {
        var aggregator = MinuteAggregator()
        XCTAssertNil(aggregator.add([.cpu: 10, .temperature: 50], at: now))
        XCTAssertNil(aggregator.add([.cpu: 30], at: now.addingTimeInterval(3)))
        let minute = try XCTUnwrap(aggregator.add([.cpu: 99], at: now.addingTimeInterval(30)))
        let database = try Database(paths.database)
        try database.insert(minute)
        let saved = try XCTUnwrap(try database.minutes(since: now.addingTimeInterval(-3600)).first)
        XCTAssertEqual(saved.start.timeIntervalSince1970, 1_800_000_000)
        XCTAssertEqual(saved.values[.cpu]?.mean, 20)
        XCTAssertEqual(saved.values[.cpu]?.peak, 30)
        XCTAssertEqual(saved.values[.temperature]?.peak, 50)
        XCTAssertNil(saved.values[.received])
    }
    func testAddsSentTrafficToAnOlderDatabase() throws {
        do {
            let database = try Database(paths.database)
            for name in ["network_sent_mean", "network_sent_peak"] { try database.query("ALTER TABLE metric_minutes DROP COLUMN \(name)") }
            try database.query("INSERT INTO metric_minutes (minute,network_mean,network_peak) VALUES (1800000000,2,3)")
        }
        let database = try Database(paths.database)
        try database.insert(MetricMinute(start: Date(timeIntervalSince1970: 1_800_000_060), samples: [[.received: 4, .sent: 5]]))
        let minutes = try database.minutes(since: .distantPast)
        XCTAssertEqual(minutes.map { $0.values[.received]?.mean }, [2, 4])
        XCTAssertEqual(minutes.map { $0.values[.sent]?.mean }, [nil, 5])
    }
    func testCompactKeepsSevenDaysOfMinutes() throws {
        let database = try Database(paths.database)
        for days in [6.9, 7.1] { try database.insert(MetricMinute(start: now.addingTimeInterval(-days * 86400), samples: [[.cpu: 1]])) }
        try database.compact(now: now)
        XCTAssertEqual(try database.minutes(since: .distantPast).count, 1)
    }
    func testSamplingSlowsOnBatteryAndInLowPowerMode() {
        XCTAssertEqual(SystemSampler.interval(onBattery: false, lowPower: false), 3)
        XCTAssertEqual(SystemSampler.interval(onBattery: true, lowPower: false), 30)
        XCTAssertEqual(SystemSampler.interval(onBattery: false, lowPower: true), 30)
    }
    func testStateShowsTheMostUrgentCondition() {
        func state(_ age: Double?, _ health: String?, update: Bool = true) -> MacState {
            Monitor.state(age: age, health: health, hasUpdate: update)
        }
        XCTAssertEqual(state(nil, nil), .stopped)
        XCTAssertEqual(state(601, "CRITICAL"), .stopped)
        XCTAssertEqual(state(60, "CRITICAL"), .alert)
        XCTAssertEqual(state(60, "DEGRADED"), .alert)
        XCTAssertEqual(state(60, "HEALTHY", update: false), .ok)
        XCTAssertEqual(state(60, "BUSY", update: false), .ok, "Work is not a problem")
        XCTAssertEqual(state(60, "HEALTHY"), .update)
    }
    func testOnlyAHigherVersionIsAnUpdate() {
        XCTAssertTrue(Monitor.isNewer("1.10.0", than: "1.9.9"))
        for tag in ["1.9.9", "1.9.8", "2.0", "2.0.0-beta", "latest", ""] { XCTAssertFalse(Monitor.isNewer(tag, than: "1.9.9"), tag) }
    }
    func testDashboardReadsChecksUpdatesAndBot() throws {
        let database = try Database(paths.database)
        try database.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-60))), "overall_status": .text("HEALTHY"), "power_source": .text("AC")])
        try database.query("INSERT INTO update_runs (started_at,status,dry_run) VALUES ('2026-12-27 04:00:00','OK',0)")
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: "\tstate = running\n") }
        let dashboard = Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: now)
        XCTAssertEqual(dashboard.state, .ok)
        XCTAssertEqual(dashboard.detail, "Last health check 1 minute ago")
        XCTAssertEqual(dashboard.rows.dropFirst().map(\.value), ["2026-12-27 04:00, OK", "Running"])
        XCTAssertEqual(dashboard.rows.map(\.good), [nil, true, true])
        let reason = "🟠 Swap · 18.00 GiB · normal: below 16, critical from 32"
        try database.insertHealth(["timestamp": .text(stamp(now)), "overall_status": .text("DEGRADED"), "issues": .text(reason)])
        let degraded = Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: now)
        XCTAssertEqual(degraded.detail, reason)
        XCTAssertFalse(degraded.critical)
        try database.insertHealth(["timestamp": .text(stamp(now)), "overall_status": .text("CRITICAL")])
        XCTAssertTrue(Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: now).critical)
        let base = healthyRunner()
        var collector = HealthCollector(runner: base, settings: try Settings.parse("{}"), sensor: { try TemperatureSample(sensors: ["tdie": 42]) })
        collector.telegramProblem = { "GPG key is locked or missing" }
        for (minute, state, detail) in [(1.0, MacState.ok, "Last health check 0 seconds ago"), (2, .alert, "🟠 Telegram secrets · unavailable · GPG key is locked or missing")] {
            let time = now.addingTimeInterval(minute * 60)
            try database.insertHealth(collector.collect(now: time, previous: try database.lastDay(now: time).first).values)
            let dashboard = Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: time)
            XCTAssertEqual(dashboard.state, state)
            XCTAssertEqual(dashboard.detail, detail)
        }
        collector.telegramProblem = { "GPG key is locked or missing · unlock: herd unlock credentials" }
        let time = now.addingTimeInterval(180)
        try database.insertHealth(collector.collect(now: time, previous: try database.lastDay(now: time).first).values)
        let locked = Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: time)
        XCTAssertEqual(locked.detail, "🟠 Telegram secrets · unavailable · GPG key is locked or missing")
        XCTAssertEqual(locked.command, "herd unlock credentials")
        XCTAssertNil(degraded.command)
        XCTAssertEqual(Monitor(paths: try Paths(environment: ["HOME": directory.path + "/none"], repository: repository), runner: runner)
            .dashboard(latestRelease: nil).state, .stopped)
    }
    func testTheWindowListsPartsInAFixedOrder() throws {
        let database = try Database(paths.database)
        try database.insert(TemperatureSample(sensors: ["tdie": 88], smc: ["Tp01": 70, "Tg0G": 99, "Tm0p": 52, "Ta0p": 58, "TW0P": 100, "TB1T": 101]), at: now)
        let levels = Monitor(paths: paths, runner: RecordingRunner()).temperatures(database, now: now, map: SensorMap(chip: "M4"))
        XCTAssertEqual(levels.map(\.name), ["CPU cores", "GPU", "Memory", "Inside case", "Chip"])
        XCTAssertEqual(levels.map(\.now), [70, 99, 52, 58, 88])
        XCTAssertNil(levels[0].five)
        XCTAssertTrue(Monitor(paths: paths, runner: RecordingRunner()).temperatures(database, now: now.addingTimeInterval(601), map: SensorMap(chip: "M4")).isEmpty)
    }
    func testTheWindowShowsTheVersionOfTheJobs() throws {
        let runner = RecordingRunner(), monitor = Monitor(paths: paths, runner: runner)
        runner.respond = { _ in ProcessResult(status: 0, output: "\tstate = running\n\tpid = 12\n") }
        XCTAssertEqual(monitor.dashboard(latestRelease: nil).ui, Application.release)
        XCTAssertEqual(monitor.dashboard(latestRelease: nil).jobs, Application.release, "nothing says otherwise")
        try atomicWrite("12 herd 0.8.0\n", to: paths.data.appendingPathComponent("bot_ready"))
        XCTAssertEqual(monitor.dashboard(latestRelease: nil).jobs, "0.8.0")
    }
    func testTheTailscaleButtonChangesOnlyItsLine() throws {
        XCTAssertFalse(try Settings.parse("{}").tailscaleAutoRestart)
        func set(_ on: Bool, _ text: String) throws -> String { try Settings.settingTailscaleAutoRestart(on, in: text) }
        XCTAssertEqual(try set(true, "# mine\ntelegram:\n  role: client # laptop\n"), "# mine\ntelegram:\n  role: client # laptop\n\ntailscale:\n  auto_restart: true\n")
        XCTAssertEqual(try set(false, "tailscale: # keep\n  # why\n  auto_restart: true  # on\nswap:\n  degraded_gib: 9\n"), "tailscale: # keep\n  # why\n  auto_restart: false  # on\nswap:\n  degraded_gib: 9\n")
        XCTAssertEqual(try set(true, "tailscale:\nswap:\n  degraded_gib: 9"), "tailscale:\n  auto_restart: true\nswap:\n  degraded_gib: 9")
        XCTAssertThrowsError(try set(true, "tailscale: {auto_restart: false}\n"))
    }
    func testTheTailscaleButtonShowsOnlyWhereItIsNeeded() throws {
        let monitor = Monitor(paths: paths, runner: RecordingRunner()), file = paths.config.appendingPathComponent("config.yaml")
        for (text, expected) in [("{}", nil), ("telegram:\n  role: notifier\n", nil), ("telegram:\n  role: client\n", false)] as [(String, Bool?)] {
            try atomicWrite(text, to: file)
            XCTAssertEqual(monitor.dashboard(latestRelease: nil).tailscale, expected, text)
        }
        try monitor.setTailscale(true)
        XCTAssertEqual(monitor.dashboard(latestRelease: nil).tailscale, true)
        XCTAssertEqual(try Settings.load(paths).telegramRole, .client)
    }
    #if os(macOS)
    func testReadsThisMac() throws {
        let sampler = SystemSampler()
        _ = sampler.read()
        Thread.sleep(forTimeInterval: 0.3)
        let sample = sampler.read()
        for metric in [MonitorMetric.cpu, .memory] {
            let value = try XCTUnwrap(sample[metric])
            XCTAssertTrue((0...100).contains(value), "\(metric): \(value)")
        }
        for metric in [MonitorMetric.received, .sent] { XCTAssertGreaterThanOrEqual(try XCTUnwrap(sample[metric]), 0) }
    }
    #endif
}
