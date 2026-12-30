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
    func testAddsInsideCaseTemperatureToAnOlderDatabase() throws {
        do {
            let database = try Database(paths.database)
            for name in ["inside_case_mean", "inside_case_peak"] { try database.query("ALTER TABLE metric_minutes DROP COLUMN \(name)") }
            try database.query("ALTER TABLE health_checks DROP COLUMN inside_case_temp")
        }
        let database = try Database(paths.database)
        try database.insert(MetricMinute(start: now, samples: [[.insideCase: 41]]))
        XCTAssertEqual(try database.minutes(since: .distantPast).first?.values[.insideCase]?.mean, 41)
        try database.insertHealth(["timestamp": .text(stamp(now)), "cpu_die_temp_avg": .number(50), "inside_case_temp": .number(41.9)])
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        XCTAssertTrue(try dispatcher.healthReply(ParsedCommand("/thermal"), now: now).plain.contains("Case °C (approx.) · 41 to 41"))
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
        let reason = "🟠 Swap · 18.00 GiB · normal: below 16, critical from 32"
        try database.insertHealth(["timestamp": .text(stamp(now)), "overall_status": .text("DEGRADED"), "issues": .text(reason)])
        XCTAssertEqual(Monitor(paths: paths, runner: runner).dashboard(latestRelease: nil, now: now).detail, reason)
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
        XCTAssertEqual(Monitor(paths: try Paths(environment: ["HOME": directory.path + "/none"], repository: repository), runner: runner)
            .dashboard(latestRelease: nil).state, .stopped)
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
