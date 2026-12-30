import CProcess
import Foundation
#if os(macOS)
import IOKit
@_silgen_name("IOHIDEventSystemClientCreate") private func createClient(_ allocator: CFAllocator?) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOHIDEventSystemClientSetMatching") private func setMatching(_ client: CFTypeRef, _ matching: CFDictionary)
@_silgen_name("IOHIDEventSystemClientCopyServices") private func copyServices(_ client: CFTypeRef) -> Unmanaged<CFArray>?
@_silgen_name("IOHIDServiceClientCopyProperty") private func copyProperty(_ service: CFTypeRef, _ key: CFString) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOHIDServiceClientCopyEvent") private func copyEvent(_ service: CFTypeRef, _ type: Int64, _ matching: Int32, _ options: Int64) -> Unmanaged<CFTypeRef>?
@_silgen_name("IOHIDEventGetFloatValue") private func floatValue(_ event: CFTypeRef, _ field: UInt32) -> Double
#endif

struct TemperatureSample: Codable, Equatable {
    // The "tdie" sensors sit on the chip but not in the CPU cores, which the SMC shows about 25 °C hotter under load.
    let cpu_die_avg: Double
    let cpu_die_max: Double
    /// Slow to rise and fall, like the air inside the case. Apple does not document it, and some Macs lack it.
    let inside_case: Double?
    let sensors: [String: Double]
    let smc: [String: Double]
    static let insideCaseKey = "Ta0p"
    init(sensors: [String: Double], smc: [String: Double] = [:]) throws {
        func valid(_ readings: [String: Double]) -> [String: Double] { readings.filter { $0.value.isFinite && $0.value > 0 && $0.value < 150 } }
        self.sensors = valid(sensors)
        self.smc = valid(smc)
        inside_case = self.smc[Self.insideCaseKey]
        let die = self.sensors.filter { $0.key.contains("tdie") }.map(\.value)
        guard !die.isEmpty else { throw VitalsError("No Apple Silicon die-temperature sensors available") }
        cpu_die_avg = (die.reduce(0, +) / Double(die.count) * 100).rounded() / 100
        cpu_die_max = ((die.max() ?? 0) * 100).rounded() / 100
    }
    /// `everything` adds all SMC temperatures; otherwise only the one inside the case is read.
    static func read(everything: Bool = false) throws -> TemperatureSample {
        #if os(macOS) && arch(arm64)
        guard let client = createClient(kCFAllocatorDefault)?.takeRetainedValue() else { throw VitalsError("Cannot open IOKit temperature service") }
        setMatching(client, ["PrimaryUsagePage": 0xFF00, "PrimaryUsage": 5] as CFDictionary)
        guard let services = copyServices(client)?.takeRetainedValue() as? [AnyObject] else { throw VitalsError("No IOKit services") }
        var sensors: [String: Double] = [:]
        for service in services {
            guard let product = copyProperty(service, "Product" as CFString)?.takeRetainedValue() as? String,
                  let event = copyEvent(service, 15, 0, 0)?.takeRetainedValue() else { continue }
            let value = floatValue(event, 15 << 16)
            if value.isFinite && value > 0 && value < 150 { sensors[product] = (value * 100).rounded() / 100 }
        }
        var readings = [mv_smc_reading](repeating: mv_smc_reading(), count: everything ? 1024 : 1)
        let count = Int(mv_smc_temperatures(everything ? nil : insideCaseKey, &readings, readings.count))
        let smc = readings.prefix(count).map { reading in
            (withUnsafeBytes(of: reading.key) { String(decoding: $0.prefix(4), as: UTF8.self) }, (reading.value * 100).rounded() / 100)
        }
        return try TemperatureSample(sensors: sensors, smc: Dictionary(smc) { first, _ in first })
        #else
        throw VitalsError("Temperature sensors require an Apple Silicon Mac")
        #endif
    }
}

struct TemperatureState: Equatable {
    var streak = 0
    var alerted = false
    var lastAlert: Int64 = 0
    init() {}
    init(text: String) throws {
        let parts = text.split(whereSeparator: \.isWhitespace)
        if parts.isEmpty { return }
        guard parts.count == 3, let streak = Int(parts[0]), streak >= 0,
              ["0", "1"].contains(parts[1]), let epoch = Int64(parts[2]), epoch >= 0 else { throw VitalsError("Invalid tempwatch_state; preserve the file and inspect it") }
        self.streak = streak; alerted = parts[1] == "1"; lastAlert = epoch
    }
    var text: String { "\(streak) \(alerted ? 1 : 0) \(lastAlert)\n" }
    enum Alert: Equatable { case spike, recovery }
    mutating func advance(average: Double, settings: Settings, now: Int64) -> Alert? {
        if average >= settings.warnAverage {
            streak += 1
            if streak >= settings.consecutive && (!alerted || now - lastAlert >= settings.realert) {
                alerted = true; lastAlert = now; return .spike
            }
        } else {
            let recovery = alerted
            streak = 0; alerted = false
            if recovery { return .recovery }
        }
        return nil
    }
}

struct TemperatureWatcher {
    let paths: Paths
    let settings: Settings
    let messenger: Messaging
    func run(sample: TemperatureSample, now: Date = Date()) async throws -> String {
        let lock = try JobLock(paths.data.appendingPathComponent("tempwatch.lock"))
        defer { withExtendedLifetime(lock) {} }
        let stateFile = paths.data.appendingPathComponent("tempwatch_state")
        var state = try TemperatureState(text: readText(stateFile))
        let previousAlert = state.alerted
        let alert = state.advance(average: sample.cpu_die_avg, settings: settings, now: Int64(now.timeIntervalSince1970))
        let database = try Database(paths.database)
        if sample.cpu_die_avg >= settings.warnAverage {
            try database.query("INSERT INTO temp_spikes (timestamp,cpu_die_temp_avg,cpu_die_temp_max,streak,alerted) VALUES (?,?,?,?,?)",
                               [.text(stamp(now)), .number(sample.cpu_die_avg), .number(sample.cpu_die_max), .number(Double(state.streak)), .number(previousAlert ? 1 : 0)])
        }
        if let alert {
            let title = alert == .spike ? "Temp Spike" : "Temp Recovered"
            try await messenger.send("\(settings.machineName) \(title)\n\(stamp(now))\nDie temp avg \(number(sample.cpu_die_avg))°C (max \(number(sample.cpu_die_max))°C), threshold \(number(settings.warnAverage))°C, streak \(state.streak).")
        }
        // A failed delivery leaves the alert state retryable on the next run.
        try atomicWrite(state.text, to: stateFile)
        return "avg=\(number(sample.cpu_die_avg))°C max=\(number(sample.cpu_die_max))°C streak=\(state.streak) alerted=\(state.alerted)"
    }
}
