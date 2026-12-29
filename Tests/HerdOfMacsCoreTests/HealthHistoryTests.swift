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
        let status = try dispatcher.healthReply(ParsedCommand("/status"), now: now)
        XCTAssertTrue(status.text.hasPrefix("🟢 HEALTHY · Mac <Mini> & Co"))
        XCTAssertEqual(status.blocks[0].html, "<b>🟢 HEALTHY</b> · Mac &lt;Mini&gt; &amp; Co")
        XCTAssertTrue(status.blocks[1].html.hasPrefix("<i>\(stamp(now))</i>"))
        XCTAssertTrue(status.plain.contains("\(stamp(now)) · Thermal pressure nominal"))
        XCTAssertTrue(status.text.contains("1.25 W mean · ~30.00 Wh"))
        XCTAssertTrue(status.text.contains("Signed in · ChatGPT"))
        XCTAssertFalse(status.text.contains("Network"))
        let tables = status.blocks.compactMap { block -> [[String]]? in
            if case .table(let rows) = block { return rows }
            return nil
        }
        XCTAssertEqual(tables.first?.last, ["Now", "4.00", "5.00", "3.00"])
        XCTAssertEqual(tables[1].map { $0[0] }, ["Window", "Now", "p50", "p90", "p99"])
        XCTAssertEqual(tables[1].map { $0[2] }, ["CPU %", "4.00", "4.00", "7.00", "7.00"])
        XCTAssertEqual(tables[1].map { $0[3] }, ["Active GiB", "1.00", "1.00", "1.00", "1.00"])
        XCTAssertEqual(tables[1].map { $0[1] }, ["Die °C", "34", "34", "37", "37"])
        XCTAssertEqual(status.blocks.dropLast().last, .heading("Sign-ins"))
        let detail = try dispatcher.healthReply(ParsedCommand("/detail"), now: now)
        XCTAssertEqual(status.blocks.prefix(2), detail.blocks.prefix(2))
        let groups = detail.blocks.compactMap { block -> [[String]]? in
            guard case .table(let rows) = block, rows.first?.first == "Window" else { return nil }
            return rows
        }
        XCTAssertEqual(groups.count, 6)
        for rows in groups {
            XCTAssertEqual(rows.map { $0[0] }, ["Window", "Now", "1m mean", "5m mean", "60m mean", "p50", "p90", "p99"])
        }
        XCTAssertEqual(groups[0].map { $0[1] }, ["Die °C", "34", "34", "33", "33", "34", "37", "37"])
        XCTAssertEqual(groups[0].map { $0[2] }, ["Hottest °C", "39", "39", "38", "38", "39", "42", "42"])
        XCTAssertEqual(groups[3][1], ["Now", "4.00", "5.00", "15.00"])
        XCTAssertEqual(groups[4][1], ["Now", "1.00", "N/A", "N/A", "183.50"])
        XCTAssertEqual(groups[5][1], ["Now", "1250.00", "N/A", "N/A"])
        for text in ["CPU · 10 cores", "Memory · 16 GiB", "192.0.2.1", "✅ Signed in · ChatGPT"] {
            XCTAssertTrue(detail.plain.contains(text), text)
        }
        XCTAssertTrue(detail.blocks.contains(.formatted([.italic("Disk SMART"), .text(" · "), .bold("Verified")])))
        XCTAssertTrue(detail.blocks.contains(.table([["Interface", "Address"], ["en1", "192.0.2.1"]])))
        XCTAssertEqual(detail.blocks.dropLast().last, .heading("Sign-ins"))
        XCTAssertEqual(detail.blocks.dropLast().last?.html, "<i>Sign-ins</i>")
        XCTAssertFalse(detail.plain.contains("🟠 Claude"))
        XCTAssertLessThan(detail.plain.utf16.count, 4000)
        let history = try dispatcher.healthReply(ParsedCommand("/history 2"), now: now)
        XCTAssertTrue(history.blocks.contains(.table(tables[1])))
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
        let reply = try dispatcher.healthReply(ParsedCommand("/detail"), now: now)
        XCTAssertTrue(reply.blocks.contains(.table([
            ["Window", "Die °C", "Hottest °C"], ["Now", "30", "N/A"],
            ["1m mean", "31", "N/A"], ["5m mean", "32", "N/A"], ["60m mean", "34", "N/A"],
            ["p50", "33", "N/A"], ["p90", "80", "N/A"], ["p99", "80", "N/A"]
        ])))
    }

    func testHourlyChartsKeepGapsAndIgnoreMissingMeasurements() throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        XCTAssertTrue(try dispatcher.healthReply(ParsedCommand("/cpu"), now: now).blocks.isEmpty)
        let db = try Database(paths.database)
        for (age, value) in [(86400, 100.0), (7250, 2.0), (7200, 6.0), (0, 8.0)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "load_avg_1": .number(value), "swap_used_mb": .number(value),
                                 "cpu_die_temp_avg": .number(value)])
        }
        for command in ["/cpu", "/memory", "/thermal"] {
            let reply = try dispatcher.healthReply(ParsedCommand(command), now: now)
            XCTAssertTrue(reply.blocks.contains(.chart(String(repeating: "·", count: 21) + "▁·█")))
            XCTAssertTrue(reply.plain.contains(command == "/thermal" ? "Die °C · 4 to 8" : "4.00 to 8.00"))
            XCTAssertTrue(reply.plain.contains("No readings"))
        }
        let swap = try dispatcher.healthReply(ParsedCommand("/swap"), now: now)
        XCTAssertTrue(swap.plain.contains("Swap · 24h"))
        XCTAssertTrue(swap.plain.contains("Swap MiB · 4.00 to 8.00"))
        XCTAssertEqual(swap.blocks.count, 4)
        XCTAssertEqual(swap.blocks.last, .chart(String(repeating: "·", count: 21) + "▁·█"))
        XCTAssertEqual(swap.blocks[2].html, "<i>Swap MiB</i> · <b>4.00</b> to <b>8.00</b>")
    }

    func testChartsStayFlatWhenEndpointsDisplayTheSameValue() throws {
        let db = try Database(paths.database)
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for (age, degrees, load) in [(7200.0, 27.1, 2.048), (0.0, 27.9, 2.052)] {
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-age))),
                                 "cpu_die_temp_avg": .number(degrees), "load_avg_1": .number(load)])
        }
        for command in ["/thermal", "/load"] {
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
        let reply = try dispatcher.healthReply(ParsedCommand("/load"), now: now)
        XCTAssertTrue(reply.plain.contains(stamp(now.addingTimeInterval(-60))))
        XCTAssertTrue(reply.blocks.contains(.table([["Load", "1m", "5m", "60m mean"], ["Now", "4.00", "5.00", "3.00"]])))
        XCTAssertTrue(reply.plain.contains("\n\nCores · 10\n\n"))
        XCTAssertTrue(reply.plain.contains("Load 1m · 3.00 to 8.00"))
        XCTAssertTrue(reply.plain.contains("Load 5m · 4.00 to 9.00"))
        XCTAssertTrue(reply.plain.contains("Load 60m · 3.50 to 10.00"))
        XCTAssertEqual(reply.blocks.filter { if case .chart = $0 { return true }; return false }.count, 3)
        XCTAssertFalse(reply.plain.contains("15m"))
        XCTAssertThrowsError(try dispatcher.healthReply(ParsedCommand("/load 5"), now: now))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testLoadHandlesMissingHistoryAndMeasurements() async throws {
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        let empty = try await dispatcher.reply(ParsedCommand("/LOAD@bot"), ack: { _ in })
        XCTAssertEqual(empty.text, "No health checks in the last 24h.")
        let db = try Database(paths.database)
        try db.insertHealth(["timestamp": .text(stamp(now)), "load_avg_5": .number(0)])
        let reply = try dispatcher.healthReply(ParsedCommand("/load"), now: now)
        XCTAssertTrue(reply.blocks.contains(.table([["Load", "1m", "5m", "60m mean"], ["Now", "N/A", "0.00", "N/A"]])))
        XCTAssertTrue(reply.plain.contains("Load 60m · No readings"))
    }

    func testSwapCommandOnlyReadsStoredMeasurements() async throws {
        let runner = RecordingRunner()
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: runner)
        let empty = try await dispatcher.reply(ParsedCommand("/SWAP@bot"), ack: { _ in })
        XCTAssertEqual(empty.text, "No health checks in the last 24h.")
        let db = try Database(paths.database)
        try db.insertHealth(["timestamp": .text(stamp(now)), "swap_used_mb": .null])
        let missing = try dispatcher.healthReply(ParsedCommand("/swap"), now: now)
        XCTAssertTrue(missing.plain.contains("Swap MiB · No readings"))
        XCTAssertThrowsError(try dispatcher.healthReply(ParsedCommand("/swap 3"), now: now))
        XCTAssertTrue(runner.calls.isEmpty)
    }

    func testHistoryCapsRowsAndUsesEachChecksOwnHourAcrossDates() throws {
        let db = try Database(paths.database)
        let dispatcher = CommandDispatcher(paths: paths, settings: try Settings.parse("{}"), runner: RecordingRunner())
        for i in 0...20 {
            let age = i < 19 ? i * 60 : 86400 + i * 60
            try db.insertHealth(["timestamp": .text(stamp(now.addingTimeInterval(-Double(age)))),
                                 "load_avg_1": .number(Double(i))])
        }
        let reply = try dispatcher.healthReply(ParsedCommand("/history 50"), now: now)
        guard case .table(let rows) = reply.blocks[1] else { return XCTFail("Missing history") }
        XCTAssertEqual(rows.count, 21)
        XCTAssertEqual(rows[1].last, "9.00")
        XCTAssertEqual(rows.last?.last, "19.50")
        XCTAssertLessThan(reply.text.utf16.count, 4000)
    }

    func testCompactOnlyWholeDaysBeforeSevenDaysAndKeepStates() throws {
        let db = try Database(paths.database)
        let old = String(stamp(now.addingTimeInterval(-9 * 86400)).prefix(10))
        for value in 1...100 {
            try db.insertHealth(["timestamp": .text(old + " 10:00:00"), "cpu_die_temp_avg": .number(Double(value)),
                                 "overall_status": .text(value == 100 ? "CRITICAL" : "HEALTHY"),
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
