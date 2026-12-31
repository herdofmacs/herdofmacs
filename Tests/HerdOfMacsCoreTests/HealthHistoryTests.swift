import XCTest
@testable import HerdOfMacsCore

final class HealthHistoryTests: TemporaryTest {
    let now = SignIns.parseISO("2026-12-20T12:00:00Z")!

    func testStatusDetailAndHistoryUseTheSameReadings() throws {
        let db = try Database(paths.database)
        let runner = RecordingRunner()
        runner.respond = { invocation in
            let output: String
            switch invocation.executable {
            case "ifconfig": output = "en1: flags\n  inet 192.0.2.1"
            default: output = "Logged in using ChatGPT"
            }
            return ProcessResult(status: 0, output: output)
        }
        let settings = try Settings.parse("machine_name: 'Mac <Mini> & Co'")
        let dispatcher = CommandDispatcher(paths: paths, settings: settings, runner: runner)
        for (age, load) in [(86400, 99.0), (3600, 7.0), (60, 2.0), (0, 4.0)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "overall_status": .text("HEALTHY"), "load_avg_1": .number(load),
                                 "load_avg_5": .number(5), "load_avg_15": .number(15),
                                 "cpu_idle_pct": .number(100 - load), "thermal_pressure": .text("nominal"),
                                 "cpu_die_temp_avg": .number(30.9 + load), "cpu_die_temp_max": .number(35.6 + load),
                                 "cpu_cores": .number(10), "memory_total_gb": .number(16), "swap_used_mb": .number(183.5),
                                 "combined_power_mw": .number(1250), "disk_smart_status": .text("Verified"),
                                 "memory_active_pages": .number(1073741824 / Double(getpagesize()))])
        }
        let status = try dispatcher.healthReply(ParsedCommand("/read_status"), now: now)
        XCTAssertTrue(status.text.hasPrefix("🟢 Mac <Mini> & Co · HEALTHY\n\(stamp(now))\n"))
        XCTAssertEqual(status.blocks[0].html, "🟢 <b>Mac &lt;Mini&gt; &amp; Co</b> · HEALTHY\n<i>\(stamp(now))</i>")
        XCTAssertFalse(status.plain.contains("Thermal pressure"))
        XCTAssertTrue(status.text.contains("🟡 Swap · 0.18 GiB for 1m · degraded from 16"), status.text)
        XCTAssertTrue(status.text.contains("⚡ Chip · 0.15 Wh in 24h · under €0.01 a day, €0.02 a year"), status.text)
        XCTAssertTrue(status.text.contains("Signed in · ChatGPT"))
        XCTAssertFalse(status.text.contains("Network"))
        let tables = status.blocks.compactMap { block -> [[String]]? in
            if case .table(let rows) = block { return rows }
            return nil
        }
        XCTAssertEqual(tables[0], [["Metric", "Now", "Usual", "Trend"], ["Load /10", "4.00", "N/A", "Needs more history"],
                                   ["CPU %", "4.00", "N/A", "Needs more history"], ["Chip avg °C", "34", "N/A", "Needs more history"],
                                   ["Chip W", "1.25", "N/A", "Needs more history"]])
        XCTAssertEqual(status.blocks.dropLast().last, .heading("Sign-ins"))
        let detail = try dispatcher.healthReply(ParsedCommand("/read_vitals"), now: now)
        XCTAssertEqual(status.blocks.prefix(2), detail.blocks.prefix(2))
        let groups = detail.blocks.compactMap { block -> [[String]]? in
            guard case .table(let rows) = block, rows.first?.first == "Metric" else { return nil }
            return rows
        }
        XCTAssertEqual(groups.count, 5)
        for rows in groups {
            XCTAssertEqual(rows[0], ["Metric", "Now", "1h avg", "p50", "p90", "p99"])
        }
        XCTAssertEqual(groups[0][1], ["Chip avg °C", "34", "33", "34", "37", "37"])
        XCTAssertEqual(groups[0][2], ["Chip hottest °C", "39", "38", "39", "42", "42"])
        XCTAssertEqual(groups[1][1], ["Load /10", "4.00", "3.00", "4.00", "7.00", "7.00"])
        XCTAssertEqual(groups[3].map { $0[1] }, ["Now", "1.00", "N/A", "N/A", "0.18"])
        XCTAssertEqual(groups[4].map { $0[1] }, ["Now", "1.25", "N/A", "N/A"])
        for text in ["CPU · 10 cores", "Memory · 16 GiB", "192.0.2.1", "✅ Signed in · ChatGPT"] {
            XCTAssertTrue(detail.plain.contains(text), text)
        }
        XCTAssertTrue(detail.blocks.contains(.formatted([.italic("Disk SMART"), .text(" · "), .bold("Verified")])))
        XCTAssertTrue(detail.blocks.contains(.table([["Interface", "Address"], ["en1", "192.0.2.1"]])))
        XCTAssertEqual(detail.blocks.dropLast(2).last, .heading("Sign-ins"))
        XCTAssertEqual(detail.blocks.dropLast(2).last?.html, "<i>Sign-ins</i>")
        XCTAssertEqual(detail.blocks.last, .formatted([.italic(Application.version)]))
        XCTAssertFalse(status.plain.contains(Application.version))
        XCTAssertFalse(detail.plain.contains("🟠 Claude"))
        XCTAssertLessThan(detail.plain.utf16.count, 4000)
        let history = try dispatcher.healthReply(ParsedCommand("/read_history 2"), now: now)
        XCTAssertTrue(history.blocks.contains(.table(tables[0])))
        XCTAssertFalse(history.plain.contains("99.00"))
        XCTAssertEqual(try db.query("SELECT * FROM health_checks").count, 4)
        XCTAssertFalse(runner.calls.contains { $0.executable == "sudo" })
    }

    func testDetailMeansUseElapsedTimeAndRoundOnlyTheFinalTemperature() throws {
        let db = try Database(paths.database)
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        let end = now.addingTimeInterval(-45)
        for (age, degrees) in [(3600, 80.0), (300, 41.1), (60, 33.9), (50, 31.7), (0, 30.9)] {
            try db.insertHealth(["timestamp": .text(stamp(end.addingTimeInterval(-Double(age)))),
                                 "cpu_die_temp_avg": .number(degrees)])
        }
        let reply = try dispatcher.healthReply(ParsedCommand("/read_vitals"), now: now)
        XCTAssertTrue(reply.blocks.contains(.table([
            ["Metric", "Now", "1h avg", "p50", "p90", "p99"],
            ["Chip avg °C", "30", "34", "33", "80", "80"], ["Chip hottest °C", "N/A", "N/A", "N/A", "N/A", "N/A"]
        ])))
    }

    func testHourlyChartsKeepGapsAndIgnoreMissingMeasurements() throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        XCTAssertTrue(try dispatcher.healthReply(ParsedCommand("/read_cpu"), now: now).blocks.isEmpty)
        let db = try Database(paths.database)
        for (age, value) in [(86400, 100.0), (7250, 2.0), (7200, 6.0), (0, 8.0)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "load_avg_1": .number(value), "swap_used_mb": .number(value * 1024),
                                 "cpu_die_temp_avg": .number(value)])
        }
        for command in ["/read_cpu", "/read_memory", "/read_thermals"] {
            let reply = try dispatcher.healthReply(ParsedCommand(command), now: now)
            XCTAssertTrue(reply.blocks.contains(.chart(String(repeating: "·", count: 21) + "▁·█")))
            XCTAssertTrue(reply.plain.contains(command == "/read_thermals" ? "Chip avg °C · 4 to 8" : "4.00 to 8.00"))
            XCTAssertTrue(reply.plain.contains("No readings"))
        }
        let swap = try dispatcher.healthReply(ParsedCommand("/read_swap"), now: now)
        XCTAssertTrue(swap.plain.contains("Swap · 24h"))
        XCTAssertTrue(swap.plain.contains("Swap GiB · 4.00 to 8.00"))
        XCTAssertEqual(swap.blocks.count, 5)
        XCTAssertEqual(swap.blocks[1], .paragraph("🟡 Swap · 8.00 GiB just now · degraded from 16"))
        XCTAssertEqual(swap.blocks.last, .chart(String(repeating: "·", count: 21) + "▁·█"))
        XCTAssertEqual(swap.blocks[3].html, "<i>Swap GiB</i> · <b>4.00</b> to <b>8.00</b>")
    }

    func testChartsStayFlatWhenEndpointsDisplayTheSameValue() throws {
        let db = try Database(paths.database)
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for (age, degrees, load) in [(7200.0, 27.1, 2.048), (0.0, 27.9, 2.052)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-age))),
                                 "cpu_die_temp_avg": .number(degrees), "load_avg_1": .number(load)])
        }
        for command in ["/read_thermals", "/read_load"] {
            let reply = try dispatcher.healthReply(ParsedCommand(command), now: now)
            XCTAssertTrue(reply.blocks.contains(.chart(String(repeating: "·", count: 21) + "▄·▄")))
        }
    }

    func testLoadShowsLatestWindowsAndChartsTheirHourlyMeans() throws {
        let db = try Database(paths.database)
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: runner)
        for (age, load, five) in [(87000, 12.0, 13.0), (86390, 8.0, 9.0), (3660, 6.0, 7.0),
                                  (120, 2.0, 3.0), (60, 4.0, 5.0), (-60, 100.0, 100.0)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "load_avg_1": .number(load), "load_avg_5": .number(five), "load_avg_15": .number(15),
                                 "cpu_cores": .number(10)])
        }
        let reply = try dispatcher.healthReply(ParsedCommand("/read_load"), now: now)
        XCTAssertTrue(reply.plain.contains(stamp(now.addingTimeInterval(-60))))
        XCTAssertTrue(reply.blocks.contains(.table([["Metric", "Now", "Usual", "Trend"], ["Load /10", "4.00", "N/A", "Needs more history"]])))
        XCTAssertTrue(reply.plain.contains("Load /10 · 3.00 to 8.00"))
        XCTAssertEqual(reply.blocks.filter { if case .chart = $0 { return true }; return false }.count, 1)
        XCTAssertThrowsError(try dispatcher.healthReply(ParsedCommand("/read_load 5"), now: now))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testLoadHandlesMissingHistoryAndMeasurements() async throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        let empty = try await dispatcher.reply(ParsedCommand("/READ_LOAD@bot"), ack: { _ in })
        XCTAssertEqual(empty.text, "No health checks in the last 24h.")
        let db = try Database(paths.database)
        try db.insertHealth(["timestamp": .text(stamp(now)), "load_avg_5": .number(0)])
        let reply = try dispatcher.healthReply(ParsedCommand("/read_load"), now: now)
        XCTAssertTrue(reply.blocks.contains(.table([["Metric", "Now", "Usual", "Trend"], ["Load", "N/A", "N/A", "N/A"]])))
        XCTAssertTrue(reply.plain.contains("Load · No readings"))
    }

    func testSwapCommandOnlyReadsStoredMeasurements() async throws {
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: runner)
        let empty = try await dispatcher.reply(ParsedCommand("/READ_SWAP@bot"), ack: { _ in })
        XCTAssertEqual(empty.text, "No health checks in the last 24h.")
        let db = try Database(paths.database)
        try db.insertHealth(["timestamp": .text(stamp(now)), "swap_used_mb": .null])
        let missing = try dispatcher.healthReply(ParsedCommand("/read_swap"), now: now)
        XCTAssertTrue(missing.plain.contains("Swap GiB · No readings"))
        XCTAssertThrowsError(try dispatcher.healthReply(ParsedCommand("/read_swap 3"), now: now))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testHistoryCapsRowsAcrossDates() throws {
        let db = try Database(paths.database)
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for i in 0...20 {
            let age = i < 19 ? i * 60 : 86400 + i * 60
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "load_avg_1": .number(Double(i))])
        }
        let reply = try dispatcher.healthReply(ParsedCommand("/read_history 50"), now: now)
        guard case .table(let rows) = reply.blocks[2] else { return XCTFail("Missing history") }
        XCTAssertEqual(rows.count, 21)
        XCTAssertEqual(rows[1][1], "0.00")
        XCTAssertEqual(rows.last?[1], "19.00")
        XCTAssertLessThan(reply.text.utf16.count, 4000)
    }

    /// One check a minute for 24 hours, newest first. `make` gets the age in minutes.
    private func day(_ make: (Int) -> [String: SQLValue]) -> [Readings.Row] {
        (0..<1440).map { age in
            var row = make(age)
            row["epoch"] = .number(now.timeIntervalSince1970 - Double(age * 60))
            return row
        }
    }

    func testStreakEndsAfterFiveMinutesWithoutAMatchOrACheck() {
        func seconds(_ ages: [Int], _ matches: Set<Int>) -> Double {
            Readings(ages.map { ["epoch": .number(Double(-$0 * 60)), "n": .number(Double($0))] }).streak { matches.contains(Int($0["n"]!.double!)) }
        }
        XCTAssertEqual(seconds([0, 1, 2, 3], [0]), 0)
        XCTAssertEqual(seconds([0, 1, 2, 3, 4], [0, 1, 4]), 240, "a short dip does not restart it")
        XCTAssertEqual(seconds([0, 1, 2, 3, 4, 5, 6, 7, 8], [0, 1, 8]), 60, "a long dip does")
        XCTAssertEqual(seconds([0, 1, 60, 61], [0, 1, 60, 61]), 60, "sleep does too")
        XCTAssertEqual(seconds([], []), 0)
    }

    func testProblemsSayHowLongTheyHaveLasted() {
        let swap = "🟠 Swap · 18.00 GiB · normal: below 16, critical from 32"
        func issues(_ minutes: Int) -> [String] { Readings(day { ["issues": $0 <= minutes ? .text(swap) : .null] }).issues() }
        XCTAssertEqual(issues(0), ["🟠 Swap · 18.00 GiB just now · normal: below 16, critical from 32"])
        XCTAssertEqual(issues(25), ["🟠 Swap · 18.00 GiB for 25m · normal: below 16, critical from 32"])
        XCTAssertEqual(issues(130), ["🟠 Swap · 18.00 GiB for 2h 10m · normal: below 16, critical from 32"])
        XCTAssertEqual(issues(1440), ["🟠 Swap · 18.00 GiB for 24h or more · normal: below 16, critical from 32"])
        let battery = "🟠 Battery · 45m left (20%) · normal: 1h or more, critical under 30m"
        XCTAssertEqual(Readings(day { _ in ["issues": .text(battery + "\n" + swap.replacingOccurrences(of: "🟠", with: "🔴"))] }).issues().first, battery)
        XCTAssertEqual(Readings(day { ["issues": .text($0 == 0 ? swap.replacingOccurrences(of: "🟠", with: "🔴") : swap)] }).issues().first?.contains("24h or more"), true,
                       "a problem that gets worse keeps its start")
    }

    func testStatusTellsUsualRecentAndLastingReadingsApart() throws {
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: "") }
        let db = try Database(paths.database)
        try db.query("BEGIN")
        for age in 0..<1440 {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age * 60)))), "overall_status": .text("HEALTHY"),
                                 "cpu_cores": .number(10), "load_avg_1": .number(age <= 62 ? 6 : 2), "cpu_idle_pct": .number(age < 5 ? 50 : 90),
                                 "cpu_die_temp_avg": .number(age < 30 ? 48 : 40), "combined_power_mw": .number(2000), "swap_used_mb": .number(0),
                                 "battery_pct": .number(65), "battery_minutes": .number(200)])
        }
        try db.query("COMMIT")
        let reply = try CommandDispatcher(paths: paths, settings: try Settings.parse("energy: {price_per_kwh: 0.5, currency: $}"), runner: runner)
            .healthReply(ParsedCommand("/read_status"), now: now)
        XCTAssertTrue(reply.blocks.contains(.paragraph("🔋 Battery · 65% · 3h 20m left\n🟢 Swap · none")), reply.plain)
        XCTAssertTrue(reply.blocks.contains(.paragraph("⚡ Chip · 48.00 Wh in 24h · $0.02 a day, $8.76 a year")), reply.plain)
        XCTAssertTrue(reply.blocks.contains(.table([
            ["Metric", "Now", "Usual", "Trend"], ["Load /10", "6.00", "up to 2.00", "High for 1h 2m, ↑ 114% in 1h"],
            ["CPU %", "50.00", "up to 10.00", "High for 4m, ↑ 133% in 1h"], ["Chip avg °C", "48", "up to 40", "High for 29m, ↑ 8 °C in 1h"],
            ["Chip W", "2.00", "up to 2.00", "Usual"]
        ])), reply.plain)
    }

    func testCompactOnlyWholeDaysBeforeSevenDaysAndKeepStates() throws {
        let db = try Database(paths.database)
        let old = String(stamp(now.addingTimeInterval(-9 * 86400)).prefix(10))
        for value in 1...100 {
            try db.insertHealth(["timestamp": .text(old + " 10:00:00"), "cpu_die_temp_avg": .number(Double(value)),
                                 "overall_status": .text(value == 100 ? "CRITICAL" : "HEALTHY"), "issues": .text("problem \(value)"),
                                 "thermal_throttled": .number(value == 100 ? 1 : 0)])
        }
        try db.insertHealth(["timestamp": .text(old + " 11:00:00"), "cpu_die_temp_avg": .null])
        let cutoffDay = String(stamp(now.addingTimeInterval(-7 * 86400)).prefix(10))
        for timestamp in [cutoffDay + " 00:01:00", stamp(now), "bad timestamp"] {
            try db.insertHealth(["timestamp": .text(timestamp)])
        }
        try db.query("INSERT INTO temp_spikes(timestamp) VALUES (?)", [.text(old)])
        try db.query("INSERT INTO update_runs(started_at) VALUES (?)", [.text(old)])
        try db.compact(now: now)
        try db.compact(now: now)
        let daily = try db.query("SELECT * FROM health_daily WHERE metric='cpu_die_temp_avg'")
        XCTAssertEqual(daily.count, 1)
        let row = try XCTUnwrap(daily.first)
        XCTAssertEqual(row["day"], .text(old))
        XCTAssertEqual(row["samples"], .number(100))
        XCTAssertTrue(try db.query("SELECT * FROM health_daily WHERE metric='issues'").isEmpty)
        XCTAssertEqual(row["mean"], .number(50.5))
        XCTAssertEqual(row["p50"], .number(50))
        XCTAssertEqual(row["p90"], .number(90))
        XCTAssertEqual(row["p99"], .number(99))
        XCTAssertEqual(try db.query("SELECT mean FROM health_daily WHERE metric='thermal_throttled'").first?["mean"], .number(0.01))
        XCTAssertEqual(try db.query("SELECT samples FROM health_daily WHERE metric='overall_status' AND state='CRITICAL'").first?["samples"], .number(1))
        XCTAssertEqual(try db.query("SELECT * FROM health_checks").count, 3)
        XCTAssertEqual(try db.query("SELECT * FROM temp_spikes").count, 1)
        XCTAssertEqual(try db.query("SELECT * FROM update_runs").count, 1)
    }

    func testCompactRollsBackOnFailure() throws {
        let db = try Database(paths.database)
        try db.insertHealth(["timestamp": .text("2026-01-01 10:00:00"), "load_avg_1": .number(1)])
        try db.query("CREATE TRIGGER blocked BEFORE DELETE ON health_checks BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        XCTAssertThrowsError(try db.compact(now: now))
        XCTAssertTrue(try db.query("SELECT * FROM health_daily").isEmpty)
        XCTAssertEqual(try db.query("SELECT * FROM health_checks").count, 1)
    }
}
