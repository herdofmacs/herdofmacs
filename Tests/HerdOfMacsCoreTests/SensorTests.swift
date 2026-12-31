import XCTest
@testable import HerdOfMacsCore

final class SensorTests: TemporaryTest {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let m1 = SensorMap(chip: "M1")

    private func sample(core: Double = 50, airflow: Double = 40, battery: Double = 30) throws -> TemperatureSample {
        try TemperatureSample(sensors: ["PMU tdie1": 42, "PMU tcal": 51.85], smc: ["Tp01": core, "Tp09": core - 5, "TaLP": airflow, "TaRF": airflow - 1, "TB1T": battery, "Ta05": 8.49])
    }
    private func tables(_ reply: BotReply) -> [[[String]]] {
        reply.blocks.compactMap { if case .table(let rows) = $0 { return rows }; return nil }
    }

    func testAKeyMeansWhatItsChipGenerationSays() {
        func part(_ key: String, _ chip: String?) -> SensorPart? { SensorMap(chip: chip).part(Sensor(source: .smc, key: key)) }
        XCTAssertEqual(part("Tf14", "M3"), .gpu)
        XCTAssertEqual(part("Tg05", "M1"), .gpu)
        XCTAssertNil(part("Tg05", "M4"))
        XCTAssertNil(part("TCMz", "M1"))
        for chip in ["M1", "M4", "M99", nil] {
            XCTAssertEqual(part("TaLP", chip), .insideCase)
            XCTAssertEqual(part("TB1T", chip), .battery)
        }
        XCTAssertNil(part("Tp01", "M99"))
        XCTAssertEqual(m1.part(Sensor(source: .hid, key: "PMU tdie3")), .chip)
        XCTAssertNil(m1.part(Sensor(source: .hid, key: "Tp01")))
    }

    func testTheAirAroundTheChipHasOneNameOnEveryMac() {
        for key in ["TaLP", "TaRF", "Ta0p"] { XCTAssertEqual(SensorMap(chip: "M4").part(Sensor(source: .smc, key: key))?.rawValue, "Inside case") }
    }
    func testHeatBands() {
        XCTAssertEqual([20, 49.9, 50, 79.9, 80, 89.9, 90, 105].map(Heat.init), [.cool, .cool, .warm, .warm, .hot, .hot, .severe, .severe])
    }

    func testStoresEverySensorAndReadsBackTheNamedOnes() throws {
        let database = try Database(paths.database)
        try database.insert(sample(), at: now.addingTimeInterval(-60))
        try database.insert(sample(core: 60), at: now)
        XCTAssertEqual(try database.query("SELECT * FROM sensors").count, 8)
        XCTAssertEqual(try database.query("SELECT * FROM sensor_readings").count, 16)
        let history = try database.sensorHistory(now: now, map: m1)
        XCTAssertEqual(history.unnamed, 2)
        XCTAssertEqual(history.levels.map(\.part), [.cpu, .chip, .insideCase, .battery])
        XCTAssertEqual(history.levels.first?.now, 60)
        XCTAssertEqual(history.changes(.cpu).map(\.key), ["Tp01", "Tp09"])
        XCTAssertEqual(try database.sensorHistory(now: now, map: SensorMap(chip: nil)).levels.map(\.part), [.chip, .insideCase, .battery])
    }

    func testStatusShowsHowLongAPartHasBeenHotAndThermalListsTheChanges() throws {
        let database = try Database(paths.database)
        for minute in 0...62 {
            // 50 °C until 4 minutes ago, then 80 °C.
            let time = now.addingTimeInterval(-Double(minute) * 60)
            try database.insert(sample(core: minute < 4 ? 80 : 50, battery: 30 + (minute < 30 ? 2 : 0)), at: time)
        }
        try database.insertHealth(["timestamp": .text(stamp(now)), "cpu_die_temp_avg": .number(42)])
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        let status = tables(try dispatcher.healthReply(ParsedCommand("/read_status"), now: now, map: m1))
        // 5m: 4 readings of 80 and 1 of 50. 15m: 4 of 80 and 11 of 50.
        XCTAssertTrue(status.contains([["Hottest °C", "1m", "5m", "15m"], ["CPU cores", "80", "74", "58"], ["Chip", "42", "42", "42"],
                                       ["Inside case", "40", "40", "40"], ["Battery", "32", "32", "32"]]), "\(status)")
        let thermal = try dispatcher.healthReply(ParsedCommand("/read_thermals"), now: now, map: m1)
        XCTAssertTrue(tables(thermal).contains([["CPU cores", "Now", "15m", "1h"], ["Tp01", "80", "+30", "+30"], ["Tp09", "75", "+30", "+30"]]), thermal.plain)
        XCTAssertTrue(tables(thermal).contains([["Battery", "Now", "15m", "1h"], ["TB1T", "32", "0", "+2"]]), thermal.plain)
        XCTAssertTrue(thermal.plain.contains("2 more sensors have no known part, and 2 of them never change."), thermal.plain)
        XCTAssertTrue(thermal.plain.contains("Chip avg °C · 42 to 42"))
    }

    func testMeansNeedReadingsForHalfOfTheirMinutes() throws {
        var history = SensorHistory()
        for minute in [0.0, 1, 40] { history.add(50, key: "TB1T", part: .battery, time: 10_000 - minute * 60) }
        XCTAssertNil(history.levels[0].five)
        history.add(50, key: "TB1T", part: .battery, time: 10_000 - 120)
        XCTAssertEqual(history.levels[0].five, 50)
        XCTAssertNil(history.levels[0].fifteen)
        XCTAssertNil(history.changes(.battery)[0].quarter)
    }

    func testAPartAlertsOnlyWhenTwoChecksInARowAreHot() async throws {
        let base = healthyRunner()
        var collector = HealthCollector(runner: base, settings: try Settings.parse("{}"), map: m1)
        let checks: [(core: Double, battery: Double, airflow: Double, warnings: [String], critical: [String])] = [
            (111, 30, 99, [], []), (106, 30, 99, ["CPU cores temperature · 106 °C · normal: below 105, critical from 110"], []),
            (112, 46, 99, ["CPU cores temperature · 112 °C · normal: below 105, critical from 110"], []),
            (110, 46, 99, ["Battery temperature · 46 °C · normal: below 45, critical from 55"], ["CPU cores temperature · 110 °C · normal: below 105, critical from 110"]),
            (104.9, 44, 99, [], [])
        ]
        for (index, check) in checks.enumerated() {
            collector.sensor = { try self.sample(core: check.core, airflow: check.airflow, battery: check.battery) }
            let report = try await HealthCheck(paths: paths, collector: collector).run(notify: false, now: now.addingTimeInterval(Double(index) * 60))
            XCTAssertEqual(report.warnings, check.warnings, "check \(index)")
            XCTAssertEqual(report.critical, check.critical, "check \(index)")
        }
        // The last check was hot too, but it is 6 minutes old.
        collector.sensor = { try self.sample(core: 115) }
        _ = try await HealthCheck(paths: paths, collector: collector).run(notify: false, now: now.addingTimeInterval(300))
        let late = try await HealthCheck(paths: paths, collector: collector).run(notify: false, now: now.addingTimeInterval(661))
        XCTAssertEqual(late.status, "HEALTHY")
    }

    func testCompactTurnsOldDaysIntoDailyPercentiles() throws {
        let database = try Database(paths.database)
        let calendar = Calendar.current, old = calendar.startOfDay(for: now.addingTimeInterval(-10 * 86400))
        for value in 1...100 { try database.insert(TemperatureSample(sensors: ["tdie": 40], smc: ["TaLP": Double(value)]), at: old.addingTimeInterval(Double(value) * 60)) }
        try database.insert(sample(), at: now)
        try database.compact(now: now)
        let row = try XCTUnwrap(try database.query("SELECT * FROM health_daily WHERE metric = 'smc:TaLP'").first)
        XCTAssertEqual(row["day"]?.string, String(stamp(old).prefix(10)))
        XCTAssertEqual(["samples", "mean", "p50", "p90", "p99"].map { row[$0]?.double }, [100, 50.5, 50, 90, 99])
        XCTAssertEqual(try database.query("SELECT DISTINCT time FROM sensor_readings").count, 1)
    }

    func testTempsJSONGroupsNamedSensorsAndKeepsTheRest() throws {
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(sample().json(m1).utf8)) as? [String: Any])
        XCTAssertEqual((object["parts"] as? [String: [String: Double]])?["Inside case"], ["TaLP": 40, "TaRF": 39])
        XCTAssertEqual((object["smc"] as? [String: Double])?["Ta05"], 8.49)
        XCTAssertEqual(object["cpu_die_max"] as? Double, 42)
    }
}
