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
        return LogReader(path: file.path)
    }
    func testGetLogsPrintsTheNewestLinesFirstAndFiltersByLevel() throws {
        let log = JobLog(job: "bot")
        let lines = try [LogLevel.ERR, .WARN, .INFO, .DEBUG].map { try XCTUnwrap(log.line("\($0)", level: $0, fields: [:], now: start)) }
        let reader = try reader(lines + ["Fatal error: crash"])
        func get(_ level: LogLevel?, _ limit: Int = 50) throws -> [String] { try reader.lines(level: level, limit: limit, pretty: false) }
        XCTAssertEqual(try get(nil), ["Fatal error: crash"] + lines.reversed())
        XCTAssertEqual(try get(.WARN), ["Fatal error: crash", lines[1], lines[0]], "A crash has no level and always shows")
        XCTAssertEqual(try get(.WARN, 2), ["Fatal error: crash", lines[1]], "The limit counts lines that match")
        XCTAssertThrowsError(try LogReader(path: directory.path + "/none").lines(level: nil, limit: 1, pretty: false)) { XCTAssertTrue("\($0)".contains("herd install")) }
    }
    func testPrettyLogsMarkEachPartAndDropControlCharacters() throws {
        let line = try XCTUnwrap(JobLog(job: "bot").line("Failed", level: .ERR, fields: ["error": "one\n\u{1B}[2Jtwo", "avg_c": decimal(57.24), "alerted": false, "streak": 1, "issues": ["a", "b"]], now: start))
        let reader = try reader([line])
        XCTAssertEqual(try reader.lines(level: nil, limit: 1, pretty: true) { text, _ in text }, [
            "2026-01-01T00:00:00.250Z ERR   bot         Failed alerted=false avg_c=57.24 issues=[a, b] streak=1\n    one\n    [2Jtwo"
        ])
        let colored = try reader.lines(level: nil, limit: 1, pretty: true) { "<\($1)>\($0)</>" }[0]
        for part in ["<90>2026-01-01T00:00:00.250Z</>", "<31>ERR  </>", "<1>bot        </>", "<36>streak</>=1", "<31>one"] { XCTAssertTrue(colored.contains(part), colored) }
    }
    func testAChildProcessDoesNotWriteTheJobLog() {
        XCTAssertNil(ProcessRunner(environment: [JobLog.variable: "update"]).environment[JobLog.variable])
    }
}
