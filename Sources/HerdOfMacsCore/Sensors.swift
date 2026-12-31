import Foundation

struct Sensor: Hashable {
    enum Source: String { case smc, hid }
    let source: Source
    let key: String
}

/// What a sensor measures. Apple documents none of them, so every assignment is an educated guess.
enum SensorPart: String, CaseIterable {
    case cpu = "CPU cores", gpu = "GPU", chip = "Chip", memory = "Memory", ssd = "SSD", battery = "Battery"
    case wifi = "Wi-Fi", insideCase = "Inside case"

    /// °C from which the part is degraded and critical. The chip has its own rule in HealthCollector; the rest never alert.
    var limits: (degraded: Double, critical: Double)? {
        switch self {
        // The cores of a Mac mini M4 stay at 100 to 105 °C under load, while macOS reports nominal thermal pressure.
        case .cpu: return (105, 110)
        case .gpu: return (90, 95)
        case .ssd: return (70, 80)
        case .battery: return (45, 55)
        case .chip, .memory, .wifi, .insideCase: return nil
        }
    }
}

/// How hot a reading is, for its colour in the window. Alerts use the limits of each part instead.
package enum Heat: Sendable {
    case cool, warm, hot, severe
    package init(_ celsius: Double) { self = celsius >= 90 ? .severe : celsius >= 80 ? .hot : celsius >= 50 ? .warm : .cool }
}

/// Maps sensors to parts for one chip generation. A generation that is not listed still gets the parts every Mac shares.
struct SensorMap {
    private let parts: [String: SensorPart]

    static let current: SensorMap = {
        #if os(macOS)
        var brand = [CChar](repeating: 0, count: 128), size = 128
        if sysctlbyname("machdep.cpu.brand_string", &brand, &size, nil, 0) == 0 { return SensorMap(chip: capture(#"^Apple ([AM]\d+)"#, in: String(cString: brand))) }
        #endif
        return SensorMap(chip: nil)
    }()

    /// `chip` is the generation, such as "M1" for an M1 Max.
    init(chip: String?) {
        var parts = Self.shared
        if let cores = chip.flatMap({ Self.generations[$0] }) {
            for (part, keys) in [(SensorPart.cpu, cores.cpu), (.gpu, cores.gpu), (.memory, cores.memory)] {
                for key in keys.split(separator: " ") { parts[String(key)] = part }
            }
        }
        self.parts = parts
    }

    func part(_ sensor: Sensor) -> SensorPart? {
        switch sensor.source {
        case .hid: return sensor.key.contains("tdie") ? .chip : nil
        case .smc: return parts[sensor.key]
        }
    }

    // From https://github.com/exelban/stats (Modules/Sensors/values.swift), except Ta0p, which was measured on a Mac mini M4.
    // One key can mean different things: Tp09 is an efficiency core on M1 and a performance core on M2.
    private static let shared: [String: SensorPart] = [
        "TH0x": .ssd, "TB1T": .battery, "TB2T": .battery, "TW0P": .wifi, "TaLP": .insideCase, "TaRF": .insideCase, "Ta0p": .insideCase
    ]
    private static let generations: [String: (cpu: String, gpu: String, memory: String)] = [
        "M1": ("Tp09 Tp0T Tp01 Tp05 Tp0D Tp0H Tp0L Tp0P Tp0X Tp0b", "Tg05 Tg0D Tg0L Tg0T", "Tm02 Tm06 Tm08 Tm09"),
        "M2": ("Tp1h Tp1t Tp1p Tp1l Tp01 Tp05 Tp09 Tp0D Tp0X Tp0b Tp0f Tp0j", "Tg0f Tg0j", ""),
        "M3": ("Te05 Te0L Te0P Te0S Tf04 Tf09 Tf0A Tf0B Tf0D Tf0E Tf44 Tf49 Tf4A Tf4B Tf4D Tf4E",
               "Tf14 Tf18 Tf19 Tf1A Tf24 Tf28 Tf29 Tf2A", ""),
        "M4": ("Te05 Te0S Te09 Te0H Tp01 Tp05 Tp09 Tp0D Tp0V Tp0Y Tp0b Tp0e",
               "Tg0G Tg0H Tg1U Tg1k Tg0K Tg0L Tg0d Tg0e Tg0j Tg0k", "Tm0p Tm1p Tm2p"),
        "M5": ("Tp00 Tp04 Tp08 Tp0C Tp0G Tp0K Tp0O Tp0R Tp0U Tp0X Tp0a Tp0d Tp0g Tp0j Tp0m Tp0p Tp0u Tp0y",
               "Tg0U Tg0X Tg0d Tg0g Tg0j Tg1Y Tg1c Tg1g", ""),
        "M6": ("Tp0j Tp0g Tp09 Tp07 Tp0m Tp0L Tp0I Tp0d Tp0E Tp0G Tp0b Tp05 Te07 Te08 Te09 Te0c Te0h Te0i",
               "Tg1e Tg0d Tg0c Tg0b Tg1c Tg1d Tg07 Tg1f Tg09 Tg0a Tg1g Tg1h", ""),
        "A18": ("Te05 Te0S Tp05 Tp0D", "Tg05 Tg0D Tg0L Tg0e", "")
    ]
}

extension TemperatureSample {
    func parts(_ map: SensorMap = .current) -> [SensorPart: [String: Double]] {
        var parts: [SensorPart: [String: Double]] = [:]
        for (source, readings) in [(Sensor.Source.hid, sensors), (.smc, smc)] {
            for (key, value) in readings {
                if let part = map.part(Sensor(source: source, key: key)) { parts[part, default: [:]][key] = value }
            }
        }
        return parts
    }
    /// What `herd temps` prints: the raw readings, and the ones with a known part again under `parts`.
    func json(_ map: SensorMap = .current) throws -> String {
        struct Output: Encodable { let cpu_die_avg, cpu_die_max: Double; let parts: [String: [String: Double]]; let sensors, smc: [String: Double] }
        let parts = Dictionary(uniqueKeysWithValues: parts(map).map { ($0.key.rawValue, $0.value) })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return String(decoding: try encoder.encode(Output(cpu_die_avg: cpu_die_avg, cpu_die_max: cpu_die_max, parts: parts, sensors: sensors, smc: smc)), as: UTF8.self)
    }
}

/// The last hour of the sensors with a known part. Ages count back from the newest reading.
struct SensorHistory {
    struct Level { let part: SensorPart; let now: Double; let five, fifteen: Double? }
    struct Change { let key: String; let now: Double; let quarter, hour: Double? }

    /// Per part and key, the value at each reading time.
    private var values: [SensorPart: [String: [Double: Double]]] = [:]
    private(set) var newest: Double?
    /// The number of sensors without a known part.
    var unnamed = 0

    mutating func add(_ value: Double, key: String, part: SensorPart, time: Double) {
        values[part, default: [:]][key, default: [:]][time] = value
        newest = max(newest ?? time, time)
    }
    mutating func add(_ sample: TemperatureSample, at now: Date, map: SensorMap) {
        for (part, readings) in sample.parts(map) {
            for (key, value) in readings { add(value, key: key, part: part, time: now.timeIntervalSince1970) }
        }
    }
    /// Each part's hottest sensor, unless the last check is more than 5 minutes old.
    func hottest(at now: Date) -> [SensorPart: Double] {
        isFresh(at: now, within: 300) ? Dictionary(uniqueKeysWithValues: levels.map { ($0.part, $0.now) }) : [:]
    }
    func isFresh(at now: Date, within seconds: Double) -> Bool { newest.map { now.timeIntervalSince1970 - $0 <= seconds } ?? false }

    /// The hottest sensor of each part, hottest part first. A mean needs readings for half of its minutes.
    var levels: [Level] {
        guard let newest else { return [] }
        return values.compactMap { part, keys -> Level? in
            var hottest: [Double: Double] = [:]
            for readings in keys.values { hottest.merge(readings) { max($0, $1) } }
            guard let now = hottest[newest] else { return nil }
            func mean(_ minutes: Double) -> Double? {
                let recent = hottest.filter { newest - $0.key < minutes * 60 }.map(\.value)
                return Double(recent.count) >= minutes / 2 ? recent.reduce(0, +) / Double(recent.count) : nil
            }
            return Level(part: part, now: now, five: mean(5), fifteen: mean(15))
        }.sorted { ($0.now, $1.part.rawValue) > ($1.now, $0.part.rawValue) }
    }
    /// Every sensor of a part, hottest first, against the mean of the five minutes around 15 minutes and 1 hour ago.
    func changes(_ part: SensorPart) -> [Change] {
        guard let newest, let keys = values[part] else { return [] }
        return keys.compactMap { key, readings -> Change? in
            guard let now = readings[newest] else { return nil }
            func since(_ age: Double) -> Double? {
                let then = readings.filter { abs(newest - $0.key - age) <= 150 }.map(\.value)
                return then.isEmpty ? nil : now - then.reduce(0, +) / Double(then.count)
            }
            return Change(key: key, now: now, quarter: since(900), hour: since(3600))
        }.sorted { ($0.now, $1.key) > ($1.now, $0.key) }
    }
}

extension Database {
    func insert(_ sample: TemperatureSample, at now: Date) throws {
        let encoder = JSONEncoder(); encoder.outputFormatting = .withoutEscapingSlashes
        for (source, readings) in [(Sensor.Source.hid, sample.sensors), (.smc, sample.smc)] where !readings.isEmpty {
            let source = SQLValue.text(source.rawValue), json = SQLValue.text(String(decoding: try encoder.encode(readings), as: UTF8.self))
            // WHERE true tells SQLite that ON belongs to the upsert and not to a join.
            try query("INSERT INTO sensors (source,key) SELECT ?, key FROM json_each(?) WHERE true ON CONFLICT DO NOTHING", [source, json])
            try query("""
                INSERT OR REPLACE INTO sensor_readings (time,sensor,value)
                SELECT ?, sensors.id, reading.value FROM json_each(?) AS reading JOIN sensors ON sensors.source = ? AND sensors.key = reading.key
                """, [.number(now.timeIntervalSince1970.rounded(.down)), json, source])
        }
    }

    func sensorHistory(now: Date, map: SensorMap = .current) throws -> SensorHistory {
        var history = SensorHistory()
        var named: [Double: (key: String, part: SensorPart)] = [:]
        let sensors = try query("SELECT id,source,key FROM sensors")
        for row in sensors {
            guard let id = row["id"]?.double, let key = row["key"]?.string, let source = row["source"].flatMap({ Sensor.Source(rawValue: $0.string) }),
                  let part = map.part(Sensor(source: source, key: key)) else { continue }
            named[id] = (key, part)
        }
        let ids = SQLValue.text("[" + named.keys.map { whole($0) }.joined(separator: ",") + "]"), end = SQLValue.number(now.timeIntervalSince1970)
        // An hour, the 150 seconds around its start, and the time since the last check.
        for row in try query("SELECT time,sensor,value FROM sensor_readings WHERE time > ? - 4000 AND time <= ? AND sensor IN (SELECT value FROM json_each(?))", [end, end, ids]) {
            guard let time = row["time"]?.double, let value = row["value"]?.double, let sensor = row["sensor"]?.double.flatMap({ named[$0] }) else { continue }
            history.add(value, key: sensor.key, part: sensor.part, time: time)
        }
        history.unnamed = sensors.count - named.count
        return history
    }

    /// Unnamed sensors that never changed in the last 24 hours. They are not real temperatures.
    func steadySensors(now: Date, map: SensorMap = .current) throws -> Int {
        try query("""
            SELECT source,key FROM sensors WHERE id IN (
            SELECT sensor FROM sensor_readings WHERE time > ? - 86400 AND time <= ? GROUP BY sensor HAVING count(*) >= 60 AND min(value) = max(value))
            """, [.number(now.timeIntervalSince1970), .number(now.timeIntervalSince1970)]).filter { row in
            guard let key = row["key"]?.string, let source = row["source"].flatMap({ Sensor.Source(rawValue: $0.string) }) else { return false }
            return map.part(Sensor(source: source, key: key)) == nil
        }.count
    }

    /// Turns each whole day before `cutoff`, a local date, into one row per sensor in `health_daily`.
    func compactSensors(before cutoff: String) throws {
        let days = try query("SELECT DISTINCT date(time,'unixepoch','localtime') AS day FROM sensor_readings WHERE time < unixepoch(?,'utc') ORDER BY day", [.text(cutoff)])
        for day in days.compactMap({ $0["day"]?.string }) {
            let bounds = "time >= unixepoch(?,'utc') AND time < unixepoch(?,'+1 day','utc')"
            try query("BEGIN IMMEDIATE")
            do {
                try query("""
                    INSERT OR REPLACE INTO health_daily (day,metric,samples,mean,p50,p90,p99)
                    SELECT ?, source || ':' || key, n, avg(value), max(CASE WHEN rank = (50*n-1)/100+1 THEN value END),
                    max(CASE WHEN rank = (90*n-1)/100+1 THEN value END), max(CASE WHEN rank = (99*n-1)/100+1 THEN value END)
                    FROM (SELECT sensor, value, row_number() OVER (PARTITION BY sensor ORDER BY value) AS rank, count(*) OVER (PARTITION BY sensor) AS n
                    FROM sensor_readings WHERE \(bounds)) JOIN sensors ON sensors.id = sensor GROUP BY sensor
                    """, [.text(day), .text(day), .text(day)])
                try query("DELETE FROM sensor_readings WHERE \(bounds)", [.text(day), .text(day)])
                try query("COMMIT")
            } catch {
                _ = try? query("ROLLBACK")
                throw error
            }
        }
    }
}
