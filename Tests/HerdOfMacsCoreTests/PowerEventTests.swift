import XCTest
@testable import HerdOfMacsCore

final class PowerEventTests: TemporaryTest {
    let boot = Date(timeIntervalSince1970: 1_797_215_903)
    func power(id: String? = "boot-2", _ records: [PowerRecord] = [], imminent: Bool = false, enabled: Bool = true, version: String = "1.0.0") -> PowerEvents {
        PowerEvents(machineName: "Mini", stateFile: directory.appendingPathComponent("last_boot"), bootID: id,
                    records: { records }, shutdownImminent: { imminent }, telegramEnabled: { enabled }, version: "herd " + version)
    }
    func testStartAfterCleanShutdownReportsDowntime() {
        let down = boot.addingTimeInterval(-125)
        XCTAssertEqual(power([.init(kind: .boot, date: boot), .init(kind: .shutdown, date: down)]).startMessage(),
                       "🟢 Mini started at \(stamp(boot))\nShut down cleanly at \(stamp(down)), down for 2 min")
    }
    func testStartWithoutShutdownRecordIsReportedAsUnclean() {
        // The older shutdown belongs to the boot before last.
        let records: [PowerRecord] = [.init(kind: .boot, date: boot), .init(kind: .boot, date: boot.addingTimeInterval(-9000)),
                                      .init(kind: .shutdown, date: boot.addingTimeInterval(-9010))]
        XCTAssertEqual(power(records).startMessage(),
                       "🟢 Mini started at \(stamp(boot))\n⚠️ No clean shutdown recorded: power loss, crash or forced power-off")
    }
    func testStartWithoutEarlierHistoryMakesNoClaim() {
        XCTAssertEqual(power([.init(kind: .boot, date: boot)]).startMessage(), "🟢 Mini started at \(stamp(boot))")
        XCTAssertNil(power([]).startMessage())
    }
    func testDowntimeUnits() {
        XCTAssertEqual([17, 125, 3600 * 5 + 120, -3].map(PowerEvents.duration), ["17 s", "2 min", "5 h 2 min", "0 s"])
    }
    func testStartIsSentOncePerBootAndRetriedUntilDelivered() async throws {
        let bot = FakeBot(), records = [PowerRecord(kind: .boot, date: boot)]
        // The first run after installation is a start of the bot, not of the Mac.
        await power(id: "boot-1", records).announceStart(bot)
        XCTAssertEqual(bot.messages, ["▶️ Mini bot started on version 1.0.0. Send /help for commands."])
        bot.messages = []
        let events = power(records)
        bot.fail = true
        await events.announceStart(bot)
        XCTAssertEqual(readText(events.stateFile), "boot-1\n")
        bot.fail = false
        await events.announceStart(bot)
        XCTAssertEqual(bot.messages, ["🟢 Mini started at \(stamp(boot))\nHerdOfMacs version 1.0.0"])
        XCTAssertEqual(readText(events.stateFile), "boot-2\n")
    }
    func testRestartSaysPauseThenBackWithDowntime() async {
        let bot = FakeBot(), up = [PowerRecord(kind: .boot, date: boot)]
        await power(up).announceStart(bot, now: boot)
        bot.messages = []
        await power(up).announceStop(bot, attempts: 1, interval: 1, now: boot.addingTimeInterval(60))
        await power(up).announceStart(bot, now: boot.addingTimeInterval(68))
        XCTAssertEqual(bot.messages, ["⏸️ Mini bot is pausing for a moment. Messages you send now wait, and I answer them when I'm back.",
                                      "▶️ Mini bot is back after 8 s on version 1.0.0. I'm answering messages again."])
    }
    /// A client stays silent about its restarts, because the gateway reports connections, but not about a new version.
    func testAStartOnAnotherVersionNamesBoth() async throws {
        let up = [PowerRecord(kind: .boot, date: boot)], ready = directory.appendingPathComponent("bot_ready")
        for client in [false, true] {
            let bot = FakeBot()
            func restart(_ version: String) async throws {
                bot.messages = []
                await power(up).announceStop(FakeBot(), attempts: 1, interval: 1, now: boot)
                let events = power(up, version: version)
                events.bootOnly = client
                // The bot can reach Telegram and record its version before an announcement gets through.
                bot.fail = true
                await events.announceStart(bot, now: boot.addingTimeInterval(4))
                try atomicWrite("7 herd \(version)\n", to: ready)
                bot.fail = false
                await events.announceStart(bot, now: boot.addingTimeInterval(5))
            }
            try atomicWrite("7 herd 1.0.0\n", to: ready)
            for (version, was) in [("1.1.0", "1.0.0"), ("1.0.0", "1.1.0")] {
                try await restart(version)
                XCTAssertEqual(bot.messages, ["▶️ Mini bot is back after 5 s on version \(version) (was \(was)). I'm answering messages again."])
            }
            try await restart("1.0.0")
            XCTAssertEqual(bot.messages, client ? [] : ["▶️ Mini bot is back after 5 s on version 1.0.0. I'm answering messages again."])
        }
    }
    func testCrashIsReportedOnceDuringACrashLoop() async {
        let bot = FakeBot(), up = [PowerRecord(kind: .boot, date: boot)]
        for seconds in [0.0, 10, 20, 30, 1000] { await power(up).announceStart(bot, now: boot.addingTimeInterval(seconds)) }
        XCTAssertEqual(bot.messages.map { $0.contains("stopped unexpectedly") }, [false, true, true])
    }
    func testTurningTelegramOffIsAStopNotAPause() async {
        let bot = FakeBot()
        await power([.init(kind: .boot, date: boot)], enabled: false).announceStop(bot, attempts: 1, interval: 1)
        XCTAssertEqual(bot.messages.map { $0.hasPrefix("⏹️ Mini bot is stopping: Telegram is turned off") }, [true])
    }
    func testSystemShutdownIsAnnouncedInsteadOfAPause() async {
        let bot = FakeBot(), up = [PowerRecord(kind: .boot, date: boot)]
        await power(up, imminent: true).announceStop(bot, attempts: 1, interval: 1)
        await power([.init(kind: .shutdown, date: boot.addingTimeInterval(60))] + up).announceStop(bot, attempts: 1, interval: 1)
        XCTAssertEqual(bot.messages.count, 2)
        XCTAssertTrue(bot.messages.allSatisfy { $0.hasPrefix("🔴 Mini is shutting down or restarting\n") })
    }
    #if os(macOS)
    func testSystemRecordsAreNewestFirst() {
        let records = PowerRecord.system()
        XCTAssertEqual(records.map(\.date), records.map(\.date).sorted(by: >))
        XCTAssertFalse(PowerEvents.systemBootID()?.isEmpty ?? true)
    }
    #endif
}
