import Foundation
import CProcess

/// A boot or shutdown in the system's login records, as `last` shows them.
struct PowerRecord: Equatable {
    enum Kind { case boot, shutdown }
    let kind: Kind
    let date: Date
    /// Newest first. Empty where the system keeps no such records.
    static func system() -> [PowerRecord] {
        var records = [mv_power_record](repeating: mv_power_record(), count: 8)
        let count = Int(mv_power_records(&records, records.count))
        return records.prefix(count).map { PowerRecord(kind: $0.is_boot != 0 ? .boot : .shutdown, date: Date(timeIntervalSince1970: $0.time)) }
    }
}

/// Tells Telegram when the Mac or the bot starts and, if the network lasts, stops.
final class PowerEvents {
    let machineName: String
    let stateFile: URL
    let bootID: String?
    let records: () -> [PowerRecord]
    let shutdownImminent: () -> Bool
    let telegramEnabled: () -> Bool
    /// "running", "recovered" (from a crash) or "paused", and since when.
    var botStateFile: URL { stateFile.deletingLastPathComponent().appendingPathComponent("bot_state") }
    /// On a client: the gateway reports connections itself, so only a boot, a shutdown and a new version count.
    var bootOnly = false
    private var announced = false
    private let version: String
    /// What the last bot that reached Telegram ran, if not this version. Read before this one records its own.
    private let replacedVersion: String?
    init(machineName: String, stateFile: URL, bootID: String? = systemBootID(), records: @escaping () -> [PowerRecord] = PowerRecord.system,
         shutdownImminent: @escaping () -> Bool = { mv_shutdown_imminent() != 0 },
         telegramEnabled: @escaping () -> Bool = { true }, version: String = Application.version) {
        let ready = readText(stateFile.deletingLastPathComponent().appendingPathComponent("bot_ready")).split(whereSeparator: \.isWhitespace)
        self.version = version.replacingOccurrences(of: "herd ", with: "")
        replacedVersion = ready.count == 3 && ready[2] != self.version ? String(ready[2]) : nil
        self.machineName = machineName; self.stateFile = stateFile; self.bootID = bootID
        self.records = records; self.shutdownImminent = shutdownImminent; self.telegramEnabled = telegramEnabled
    }
    static func systemBootID() -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        return mv_boot_id(&buffer, buffer.count) == 0 ? String(cString: buffer) : nil
    }
    static func duration(_ seconds: Double) -> String {
        let seconds = max(0, Int(seconds)), minutes = seconds / 60
        if minutes == 0 { return "\(seconds) s" }
        return minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min"
    }
    func startMessage() -> String? {
        let records = records()
        guard let index = records.firstIndex(where: { $0.kind == .boot }) else { return nil }
        let boot = records[index].date
        let started = "🟢 \(machineName) started at \(stamp(boot))"
        guard let previous = records.dropFirst(index + 1).first else { return started }
        guard previous.kind == .shutdown else { return started + "\n⚠️ No clean shutdown recorded: power loss, crash or forced power-off" }
        return started + "\nShut down cleanly at \(stamp(previous.date)), down for \(Self.duration(boot.timeIntervalSince(previous.date)))"
    }
    /// Says that the bot is back, unless the boot message already does. Call
    /// again after a failure: state is saved only once Telegram has accepted
    /// the message.
    func announceStart(_ messenger: Messaging, now: Date = Date()) async {
        guard !announced else { return }
        do {
            let saved = readText(stateFile).trimmingCharacters(in: .whitespacesAndNewlines)
            // Without a saved boot this is a new installation, not a start of the Mac.
            let booted = bootID != nil && !saved.isEmpty && saved != bootID
            let last = readText(botStateFile).split(whereSeparator: \.isWhitespace)
            let clean = last.isEmpty || last[0] == "paused"
            let elapsed = last.last.flatMap { Double($0) }.map { now.timeIntervalSince1970 - $0 } ?? 0
            // launchd restarts a crashing bot every 10 seconds: report the first crash only.
            let crashLoop = last.first == "recovered" && elapsed < 600
            let running = "version \(version)" + (replacedVersion.map { " (was \($0))" } ?? "")
            if let message = booted ? startMessage() : nil { try await messenger.send(BotReply(naming: machineName, message + "\nHerdOfMacs \(running)")) }
            else if bootOnly && replacedVersion == nil {}
            else if last.isEmpty { try await messenger.send(BotReply(naming: machineName, "▶️ \(machineName) bot started on \(running). Send /help for commands.")) }
            else if clean { try await messenger.send(BotReply(naming: machineName, "▶️ \(machineName) bot is back after \(Self.duration(elapsed)) on \(running). I'm answering messages again.")) }
            else if !crashLoop { try await messenger.send(BotReply(naming: machineName, "▶️ \(machineName) bot is back on \(running). I'm answering messages again.\n⚠️ It stopped unexpectedly: a crash or a forced stop")) }
            if let bootID, saved != bootID { try atomicWrite(bootID + "\n", to: stateFile) }
            try saveBotState(clean || booted ? "running" : "recovered", now)
            announced = true
        } catch { log("Could not announce the start", error: error) }
    }
    private func saveBotState(_ state: String, _ now: Date) throws {
        try atomicWrite("\(state) \(Int(now.timeIntervalSince1970))\n", to: botStateFile)
    }
    /// Call once the bot is told to stop. launchd does not say why, so a stop
    /// that is neither a shutdown nor Telegram being turned off is a pause.
    /// The shutdown record can appear shortly after the signal.
    func announceStop(_ messenger: Messaging, attempts: Int = 8, interval: UInt64 = 250_000_000, now: Date = Date()) async {
        do { try saveBotState("paused", now) } catch { log("Could not save the bot state", error: error) }
        var shutdown = false
        for attempt in 1...attempts {
            shutdown = shutdownImminent() || records().first?.kind == .shutdown
            if shutdown { break }
            if attempt < attempts { try? await Task.sleep(nanoseconds: interval) }
        }
        if bootOnly && !shutdown { return }
        let message: String
        if shutdown { message = "🔴 \(machineName) is shutting down or restarting\n\(stamp())" }
        else if !telegramEnabled() { message = "⏹️ \(machineName) bot is stopping: Telegram is turned off in config.yaml. I can't answer until it is turned on again." }
        else { message = "⏸️ \(machineName) bot is pausing for a moment. Messages you send now wait, and I answer them when I'm back." }
        do { try await messenger.send(BotReply(naming: machineName, message)) }
        catch { log("Could not announce the stop", error: error) }
    }
}
