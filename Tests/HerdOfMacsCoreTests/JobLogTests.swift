import XCTest
@testable import HerdOfMacsCore

final class JobLogTests: TemporaryTest {
    private let start = Date(timeIntervalSince1970: 1_767_225_600.25)

    func testALineIsOneJSONObjectWithTheUTCTimeAndLevelFirst() throws {
        let line = try XCTUnwrap(JobLog(job: "tempwatch").line("Two\nlines", level: .INFO, fields: ["avg_c": decimal(57.24), "output": "/tmp/x"], now: start))
        XCTAssertEqual(line, #"{"time":"2026-01-01T00:00:00.250Z","level":"INFO","avg_c":57.24,"job":"tempwatch","message":"Two\nlines","output":"/tmp/x"}"#)
        XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
    }
    func testARepeatedProblemIsLoggedOnceAnHourWithACount() throws {
        let log = JobLog(job: "bot")
        func line(_ error: String, after seconds: Double) -> String? {
            log.line("Bot request failed", level: .ERR, fields: ["error": error], now: start.addingTimeInterval(seconds))
        }
        XCTAssertNotNil(line("HTTP 409", after: 0))
        XCTAssertNil(line("HTTP 409", after: 2))
        XCTAssertNotNil(line("HTTP 502", after: 3), "Another error is news")
        XCTAssertNil(line("HTTP 409", after: 4))
        XCTAssertTrue(try XCTUnwrap(line("HTTP 409", after: 3600)).contains(#""skipped_repeats":2"#))
        for level in [LogLevel.INFO, .INFO, .ERR, .ERR] { XCTAssertNotNil(log.line("Credential reload", level: level, fields: [:], now: start)) }
    }
    func testTheMenuBarAppAppendsToTheLog() throws {
        let file = directory.appendingPathComponent("log.jsonl")
        try atomicWrite("{}\n", to: file)
        let log = JobLog(job: "menu-bar", path: file.path)
        for text in ["one", "two"] { log.write(text) }
        XCTAssertEqual(readText(file), "{}\none\ntwo\n")
    }
    private func reader(_ lines: [String]) throws -> LogReader {
        let file = directory.appendingPathComponent("log.jsonl")
        try atomicWrite(lines.map { $0 + "\n" }.joined(), to: file)
        return LogReader(path: file.path, older: [])
    }
    func testGetLogsPrintsTheNewestLinesFirstAndFiltersByLevel() throws {
        let log = JobLog(job: "bot")
        let lines = try [LogLevel.ERR, .WARN, .INFO, .DEBUG].map { try XCTUnwrap(log.line("\($0)", level: $0, fields: [:], now: start)) }
        let reader = try reader(lines + ["Fatal error: crash"])
        func get(_ level: LogLevel?, _ limit: Int = 50) throws -> [String] { try reader.lines(level: level, limit: limit, pretty: false) }
        XCTAssertEqual(try get(nil), ["Fatal error: crash"] + lines.reversed())
        XCTAssertEqual(try get(.WARN), ["Fatal error: crash", lines[1], lines[0]], "A crash has no level and always shows")
        XCTAssertEqual(try get(.WARN, 2), ["Fatal error: crash", lines[1]], "The limit counts lines that match")
        XCTAssertEqual(try reader.lines(level: .WARN, since: start, limit: 2, pretty: false), ["Fatal error: crash", lines[1]])
        XCTAssertEqual(try reader.lines(level: nil, since: start.addingTimeInterval(1), limit: .max, pretty: false), ["Fatal error: crash"], "A crash has no time, and no older line comes after it")
        XCTAssertThrowsError(try LogReader(path: directory.path + "/none", older: []).lines(level: nil, limit: 1, pretty: false)) { XCTAssertTrue("\($0)".contains("herd install")) }
    }
    func testPrettyLogsMarkEachPartAndDropControlCharacters() throws {
        let line = try XCTUnwrap(JobLog(job: "bot").line("Failed", level: .ERR, fields: ["error": "one\n\u{1B}[2Jtwo", "avg_c": decimal(57.24), "alerted": false, "streak": 1, "issues": ["a", "b"]], now: start))
        let reader = try reader([line])
        XCTAssertEqual(try reader.lines(level: nil, limit: 1, pretty: true) { text, _ in text }, [
            "2026-01-01T00:00:00.250Z ERR   bot         Failed alerted=false avg_c=57.24 streak=1\n    a\n    b\n    one\n    [2Jtwo"
        ])
        let colored = try reader.lines(level: nil, limit: 1, pretty: true) { "<\($1)>\($0)</>" }[0]
        for part in ["<90>2026-01-01T00:00:00.250Z</>", "<31>ERR  </>", "<90>bot        </>", "<36>streak</>=1", "\n    one"] { XCTAssertTrue(colored.contains(part), colored) }
    }
    func testTheLogRotatesOnceADayAndKeepsEightDays() throws {
        let file = directory.appendingPathComponent("log.jsonl"), rotation = LogRotation(path: file.path, archive: paths.data)
        let log = JobLog(job: "tempwatch", path: file.path)
        func day(_ number: Int) -> Date { start.addingTimeInterval(Double(number) * 86400) }
        try rotation.rotate(every: 86400, keep: 8 * 86400, now: start)
        XCTAssertEqual(rotation.older, [], "No log yet")
        log.write("Fatal error: crash")
        for number in 0..<12 {
            try rotation.rotate(every: 86400, keep: 8 * 86400, now: day(number))
            // The name holds the first line's time and the age counts from the last line.
            if let newest = rotation.older.first { try FileManager.default.setAttributes([.modificationDate: day(number - 1).addingTimeInterval(86399.5)], ofItemAtPath: newest.path) }
            log.write(try XCTUnwrap(log.line("day \(number)", level: .INFO, fields: [:], now: day(number))))
            try rotation.rotate(every: 86400, keep: 8 * 86400, now: day(number).addingTimeInterval(86399))
            XCTAssertTrue(readText(file).contains("day \(number)"), "The same UTC day stays in one file")
        }
        XCTAssertEqual(rotation.older.count, 8)
        XCTAssertEqual(rotation.older.last?.lastPathComponent, "herdofmacs-2026-01-04T000000.250Z.log")
        let lines = try LogReader(path: file.path, older: rotation.older).lines(level: nil, limit: 3, pretty: false)
        XCTAssertEqual(lines.map { JobLog.last("tempwatch", in: $0) }, ["day 11", "day 10", "day 9"], "herd get logs goes on in the older files")
        let recent = try LogReader(path: file.path, older: rotation.older).lines(level: nil, since: day(9), limit: .max, pretty: false)
        XCTAssertEqual(recent.map { JobLog.last("tempwatch", in: $0) }, ["day 11", "day 10", "day 9"], "--since stops at its time, also in an older file")
        try rotation.rotate(every: 86400, keep: 8 * 86400, now: day(12)) { true }
        XCTAssertTrue(readText(file).contains("day 11"), "An update puts the move off")
        XCTAssertEqual(rotation.older.map(\.lastPathComponent).last, "herdofmacs-2026-01-05T000000.250Z.log", "The deletion goes on")
        try rotation.rotate(every: 86400, keep: 3 * 86400, now: day(12)) { true }
        XCTAssertEqual(rotation.older.count, 2, "A shorter log.keep deletes more")
    }
    func testAnOpenOutputFollowsTheRotatedLogAndNothingElse() throws {
        let file = directory.appendingPathComponent("log.jsonl"), other = directory.appendingPathComponent("other.txt")
        let rotation = LogRotation(path: file.path, archive: paths.data), log = JobLog(job: "bot", path: file.path)
        log.write(try XCTUnwrap(log.line("old", level: .INFO, fields: [:], now: start)))
        let bot = try XCTUnwrap(JobLog.handle(file.path)), redirected = try XCTUnwrap(JobLog.handle(other.path))
        try rotation.rotate(every: 3600, keep: 8 * 86400, now: start.addingTimeInterval(3600))
        bot.write(Data("late\n".utf8))
        for text in ["one\n", "two\n"] {
            rotation.follow([bot.fileDescriptor, redirected.fileDescriptor])
            bot.write(Data(text.utf8)); redirected.write(Data(text.utf8))
        }
        XCTAssertTrue(readText(try XCTUnwrap(rotation.older.first)).hasSuffix("late\n"), "A line between the move and the switch is kept")
        XCTAssertEqual(readText(file), "one\ntwo\n")
        XCTAssertEqual(readText(other), "one\ntwo\n")
        try FileManager.default.removeItem(at: file)
        rotation.follow([bot.fileDescriptor]); bot.write(Data("three\n".utf8))
        XCTAssertEqual(readText(file), "three\n", "A deleted log comes back")
    }
    func testTheLogIsInTheStateFolderOfItsOwner() throws {
        let home = directory.appendingPathComponent("owner"), name = "/herdofmacs/herdofmacs.log"
        func path(_ environment: [String: String] = [:]) -> String { JobLog.path(home: home, environment: environment) }
        XCTAssertEqual(path(), home.path + "/.local/state" + name)
        XCTAssertEqual(path(["XDG_STATE_HOME": "/custom/state"]), "/custom/state" + name)
        XCTAssertEqual(path(["XDG_STATE_HOME": "relative"]), path(), "XDG says to ignore a relative path")
        // The menu bar app has no shell variables, so it follows the installed jobs, but not to /tmp.
        let job = home.appendingPathComponent("Library/LaunchAgents/com.herdofmacs.healthcheck.plist")
        for (installed, expected) in [("/tmp/herdofmacs.jsonl", path()), ("/custom/state/herdofmacs/herdofmacs.jsonl", "/custom/state" + name), ("/custom/state" + name, "/custom/state" + name)] {
            try atomicWrite(String(decoding: PropertyListSerialization.data(fromPropertyList: ["StandardOutPath": installed], format: .xml, options: 0), as: UTF8.self), to: job)
            XCTAssertEqual(path(), expected)
        }
        XCTAssertEqual(path(["XDG_STATE_HOME": "/other"]), "/custom/state" + name, "herd get logs reads what the jobs write")
        XCTAssertEqual(JobLog.path(home: home, environment: ["XDG_STATE_HOME": "/other"], installing: true), "/other" + name)
    }
    func testTheOldLogsAreTheOnesFromTmpAndFrom0151() {
        XCTAssertTrue(JobLog.file.hasSuffix("/herdofmacs/herdofmacs.log"), JobLog.file)
        XCTAssertEqual(JobLog.old, ["/tmp/herdofmacs.jsonl", String(JobLog.file.dropLast(4)) + ".jsonl"])
    }
    func testAJobThatStartsWithTheOldLogMovesToTheNewOne() throws {
        let old = directory.appendingPathComponent("old.jsonl"), file = directory.appendingPathComponent("state/log.jsonl")
        let rotation = LogRotation(path: file.path, archive: paths.data, old: ["/nonexistent/log.jsonl", old.path]), before = JobLog(job: "update", path: old.path)
        before.write(try XCTUnwrap(before.line("before", level: .INFO, fields: [:], now: start)))
        try rotation.rotate(every: 86400, keep: 8 * 86400, now: start) { true }
        XCTAssertTrue(rotation.older.isEmpty, "An update puts the move off")
        let job = try XCTUnwrap(JobLog.handle(old.path))
        rotation.follow([job.fileDescriptor]); job.write(Data("new\n".utf8))
        XCTAssertEqual(readText(file), "new\n")
        try rotation.rotate(every: 86400, keep: 8 * 86400, now: start)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(readText(try XCTUnwrap(rotation.older.first)).contains("before"), "get logs still finds it")
        for folder in [file.deletingLastPathComponent(), rotation.archive] {
            XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o700, folder.path)
        }
        // Another program's link or file in /tmp stays where it is.
        let other = directory.appendingPathComponent("other.jsonl")
        before.write(try XCTUnwrap(before.line("again", level: .INFO, fields: [:], now: start.addingTimeInterval(7200))))
        try FileManager.default.moveItem(at: old, to: other)
        try FileManager.default.createSymbolicLink(at: old, withDestinationURL: other)
        try rotation.rotate(every: 86400, keep: 8 * 86400, now: start)
        XCTAssertEqual(rotation.older.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }
    func testTheLogSettingsAreHoursOrDays() throws {
        for (text, hours) in ["{}": 24, "log: {rotate_every: 12h}": 12, "log: {rotate_every: 8d}": 192] as [String: Double] {
            XCTAssertEqual(try Settings.parse(text).logInterval, hours * 3600)
        }
        XCTAssertEqual(try Settings.parse("{}").logKeep, 8 * 86400)
        XCTAssertEqual(try Settings.parse("log: {keep: 30d}").logKeep, 30 * 86400)
        for text in ["0d", "1", "1w", "-1d", "1000h", "1.5d"] {
            for name in ["rotate_every", "keep"] {
                XCTAssertThrowsError(try Settings.parse("log: {\(name): \"\(text)\"}"), text) { XCTAssertTrue("\($0)".contains("log.\(name)")) }
            }
        }
    }
    func testAChildProcessDoesNotWriteTheJobLog() {
        XCTAssertNil(ProcessRunner(environment: [JobLog.variable: "update"]).environment[JobLog.variable])
    }
}
