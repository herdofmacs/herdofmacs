import Foundation
import XCTest
@testable import HerdOfMacsCore

private struct LockedSecrets: SecretCapturing {
    func capture(arguments: [String], home: URL, gpgHome: String) throws -> String { throw SecretFailure(reason: "GPG key is locked or missing", description: "", isLocked: true) }
}

/// A locked GPG key must not lose an alert, and must not stop the bot for good.
final class OutboxTests: TemporaryTest {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var outbox: Outbox { Outbox(paths: paths) }
    private func locked() throws -> OutboxMessenger {
        try XCTUnwrap(Telegram.notifier(paths, settings: Settings.parse("{}"), process: LockedSecrets()) as? OutboxMessenger)
    }

    func testOnlyALockedKeySavesAndOffStaysOff() throws {
        _ = try locked()
        XCTAssertTrue(try Telegram.notifier(paths, settings: Settings.parse("telegram: {enabled: false}"), process: LockedSecrets()) is ConsoleMessenger)
        struct Broken: SecretCapturing { func capture(arguments: [String], home: URL, gpgHome: String) throws -> String { throw SecretFailure(reason: "dotsecenv: x", description: "x") } }
        XCTAssertThrowsError(try Telegram.notifier(paths, settings: Settings.parse("{}"), process: Broken()))
    }
    func testTheErrorNamesTheKeyAndTheCommand() throws {
        func text() throws -> String {
            do { _ = try Credentials.load(paths, settings: Settings.parse("{}"), process: LockedSecrets()); return "" } catch { return "\(error)" }
        }
        XCTAssertEqual(try text(), "Cannot access the GPG key; run `herd unlock credentials` in a terminal.")
        let key = String(repeating: "AB", count: 20)
        try atomicWrite("login:\n  fingerprint: \(key)\n", to: paths.home.appendingPathComponent(".config/dotsecenv/config"))
        XCTAssertEqual(try text(), "Cannot access GPG key \(key); run `herd unlock credentials` in a terminal.")
    }
    func testTheBotSendsSavedMessagesInOrderAndKeepsWhatFails() async throws {
        let first = BotReply(blocks: [.health("Mini", "DEGRADED", at: "now"), .table([["a", "b"]])])
        try outbox.save(first, now: now); try outbox.save(BotReply(text: "second"), now: now)
        let transport = FakeBot()
        let bot = try BotLoop(transport: transport, offsetFile: directory.appendingPathComponent("offset"), outbox: outbox, now: { [now] in now.addingTimeInterval(60) }) { _, _ in BotReply(text: "") }
        transport.fail = true
        do { try await bot.sendSaved(); XCTFail("It hid the failure") } catch {}
        transport.fail = false
        try await bot.sendSaved(); try await bot.sendSaved()
        XCTAssertEqual(transport.replies, [first, BotReply(text: "second")])
    }
    func testLateMessagesSayWhenAndOldOrManyAreDropped() async throws {
        try outbox.save(BotReply(text: "too old"), now: now.addingTimeInterval(-86401))
        try outbox.save(BotReply(text: "late"), now: now.addingTimeInterval(-301))
        var sent: [String] = []
        try await outbox.flush(now: now) { sent.append($0.text) }
        XCTAssertEqual(sent, ["Late: this is from \(stamp(now.addingTimeInterval(-301))), when the GPG key was locked.\n\nlate"])
        for index in 0..<60 { try outbox.save(BotReply(text: "\(index)"), now: now) }
        sent = []
        try await outbox.flush(now: now) { sent.append($0.text) }
        XCTAssertEqual(sent, (10..<60).map(String.init))
    }
    func testARepeatReplacesOnlyTheLastMessage() async throws {
        for (text, kind) in [("a", "health DEGRADED"), ("b", "health DEGRADED"), ("spike", nil), ("c", "health DEGRADED"), ("d", "health HEALTHY")] as [(String, String?)] {
            try outbox.save(BotReply(text: text), kind: kind, now: now)
        }
        var sent: [String] = []
        try await outbox.flush(now: now) { sent.append($0.text) }
        XCTAssertEqual(sent, ["b", "spike", "c", "d"])
    }
    func testAnUpdateWithALockedKeyStartsNothingAndSavesWhy() async throws {
        let runner = RecordingRunner()
        let status = try await Updater(paths: paths, settings: try Settings.parse("machine_name: Mini"), runner: runner, messenger: locked()).run()
        XCTAssertEqual(status, 1)
        XCTAssertEqual(try Database(paths.database).query("SELECT status FROM update_runs").first?["status"]?.string, "SKIPPED")
        XCTAssertTrue(runner.calls.isEmpty, "\(runner.calls)")
        var sent: [String] = []
        try await outbox.flush { sent.append($0.text) }
        XCTAssertEqual(sent.count, 1)
        XCTAssertTrue(sent[0].hasPrefix("⚪ Update skipped · Mini") && sent[0].contains("herd unlock credentials"), sent[0])
    }
    func testTemperatureAlertsAreSavedWhileTheKeyIsLocked() async throws {
        let settings = try Settings.parse("machine_name: Mini")
        for minute in 0..<60 {
            _ = try await TemperatureWatcher(paths: paths, settings: settings, messenger: locked()).run(sample: TemperatureSample(sensors: ["tdie": 99]), now: now.addingTimeInterval(Double(minute) * 60))
        }
        var sent: [String] = []
        try await outbox.flush { sent.append($0.text) }
        XCTAssertTrue(sent.contains { $0.contains("Temp Spike") }, "\(sent)")
    }
    func testTheBotWaitsForTheKeyAndStopsForOtherFailures() async throws {
        var tries = 0, told = 0
        let found = try await Credentials.whenUnlocked(every: 0.01, stopping: { false }, waiting: { told += 1 }) {
            tries += 1
            if tries < 3 { throw SecretFailure(reason: "", description: "", isLocked: true) }
            return Credentials(token: "1:a", chatID: "42")
        }
        XCTAssertEqual(found?.chatID, "42"); XCTAssertEqual(tries, 3)
        XCTAssertEqual(told, 2, "each wait tells the gateway")
        do { _ = try await Credentials.whenUnlocked(stopping: { false }) { throw SecretFailure(reason: "no secret", description: "") }; XCTFail("It waited") } catch {}
        let stopped = try await Credentials.whenUnlocked(stopping: { true }) { throw SecretFailure(reason: "", description: "", isLocked: true) }
        XCTAssertNil(stopped)
    }
}
