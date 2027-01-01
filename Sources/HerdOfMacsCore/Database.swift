import Foundation
import CSQLite

enum SQLValue: Equatable {
    case text(String), number(Double), null
    var string: String {
        switch self {
        case .text(let s): return s
        case .number(let n): return String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), n)
        case .null: return "N/A"
        }
    }
    var double: Double? {
        switch self { case .number(let n): return n; case .text(let s): return Double(s); case .null: return nil }
    }
}

final class Database {
    private var handle: OpaquePointer?
    init(_ url: URL, readOnly: Bool = false) throws {
        if !readOnly { try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true) }
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(url.path, &handle, flags | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            throw VitalsError("SQLite: \(message)")
        }
        sqlite3_busy_timeout(handle, 5000)
        if !readOnly { try migrate() }
    }
    deinit { sqlite3_close(handle) }
    @discardableResult
    func query(_ sql: String, _ values: [SQLValue] = []) throws -> [[String: SQLValue]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_bind_parameter_count(statement) == values.count else { throw VitalsError("SQLite parameter count mismatch") }
        for (index, value) in values.enumerated() {
            let result: Int32
            switch value {
            case .null: result = sqlite3_bind_null(statement, Int32(index + 1))
            case .number(let n): result = sqlite3_bind_double(statement, Int32(index + 1), n)
            case .text(let s): result = sqlite3_bind_text(statement, Int32(index + 1), s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            guard result == SQLITE_OK else { throw error() }
        }
        var rows: [[String: SQLValue]] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_DONE { return rows }
            guard result == SQLITE_ROW else { throw error() }
            var row: [String: SQLValue] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER, SQLITE_FLOAT: row[name] = .number(sqlite3_column_double(statement, index))
                case SQLITE_NULL: row[name] = .null
                default: row[name] = .text(String(cString: sqlite3_column_text(statement, index)))
                }
            }
            rows.append(row)
        }
    }
    var lastID: Int64 { sqlite3_last_insert_rowid(handle) }
    private func error() -> VitalsError { VitalsError("SQLite: \(String(cString: sqlite3_errmsg(handle)))") }
    private func migrate() throws {
        try query("""
        CREATE TABLE IF NOT EXISTS health_checks (
        id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL,
        thermal_pressure TEXT, cpu_die_temp_avg REAL, cpu_die_temp_max REAL,
        cpu_power_mw REAL, gpu_power_mw REAL, combined_power_mw REAL,
        e_cluster_freq_mhz INTEGER, p_cluster_freq_mhz INTEGER, e_cluster_idle_pct REAL, p_cluster_idle_pct REAL,
        cpu_user_pct REAL, cpu_sys_pct REAL, cpu_idle_pct REAL, memory_total_gb INTEGER,
        memory_free_pages INTEGER, memory_active_pages INTEGER, memory_compressed_pages INTEGER,
        swap_used_mb REAL, disk_smart_status TEXT, load_avg_1 REAL, load_avg_5 REAL, load_avg_15 REAL,
        cpu_cores INTEGER, thermal_throttled INTEGER, power_source TEXT, overall_status TEXT)
        """)
        let columns = try query("PRAGMA table_info(health_checks)").compactMap { $0["name"]?.string }
        for name in ["cpu_die_temp_avg", "cpu_die_temp_max"] where !columns.contains(name) {
            try query("ALTER TABLE health_checks ADD COLUMN \(name) REAL")
        }
        for (name, type) in [("issues", "TEXT"), ("battery_pct", "REAL"), ("battery_minutes", "REAL")] where !columns.contains(name) {
            try query("ALTER TABLE health_checks ADD COLUMN \(name) \(type)")
        }
        try query("CREATE INDEX IF NOT EXISTS health_time ON health_checks(timestamp)")
        try query("""
        CREATE TABLE IF NOT EXISTS health_daily (
        day TEXT NOT NULL, metric TEXT NOT NULL, state TEXT NOT NULL DEFAULT '',
        samples INTEGER NOT NULL, mean REAL, p50 REAL, p90 REAL, p99 REAL,
        PRIMARY KEY(day, metric, state))
        """)
        // Every temperature sensor, one reading per health check. Sensors.swift guesses what each one measures.
        try query("CREATE TABLE IF NOT EXISTS sensors (id INTEGER PRIMARY KEY, source TEXT NOT NULL, key TEXT NOT NULL, UNIQUE(source, key))")
        try query("""
        CREATE TABLE IF NOT EXISTS sensor_readings (
        time INTEGER NOT NULL, sensor INTEGER NOT NULL, value REAL NOT NULL, PRIMARY KEY(time, sensor)) WITHOUT ROWID
        """)
        try query("""
        CREATE TABLE IF NOT EXISTS temp_spikes (
        id INTEGER PRIMARY KEY AUTOINCREMENT, timestamp TEXT NOT NULL, cpu_die_temp_avg REAL,
        cpu_die_temp_max REAL, streak INTEGER, alerted INTEGER)
        """)
        try query("""
        CREATE TABLE IF NOT EXISTS update_runs (
        id INTEGER PRIMARY KEY AUTOINCREMENT, started_at TEXT NOT NULL, finished_at TEXT,
        duration_s REAL, status TEXT, exit_code INTEGER, ok_steps INTEGER,
        failed_steps TEXT, upgraded TEXT, restarted TEXT, log_path TEXT)
        """)
        let metrics = MonitorMetric.allCases.map { "\($0.rawValue)_mean REAL, \($0.rawValue)_peak REAL" }
        // One row a minute from the menu bar app. `minute` is its start in Unix time.
        try query("CREATE TABLE IF NOT EXISTS metric_minutes (minute INTEGER PRIMARY KEY, \(metrics.joined(separator: ", ")))")
        let minuteColumns = try query("PRAGMA table_info(metric_minutes)").compactMap { $0["name"]?.string }
        for name in ["network_sent_mean", "network_sent_peak"] where !minuteColumns.contains(name) {
            try query("ALTER TABLE metric_minutes ADD COLUMN \(name) REAL")
        }
        try query("""
        CREATE TABLE IF NOT EXISTS machines (
        id TEXT PRIMARY KEY, name TEXT NOT NULL, state TEXT NOT NULL, topic INTEGER,
        first_seen REAL NOT NULL, last_seen REAL NOT NULL, connected_since REAL NOT NULL, announced TEXT NOT NULL)
        """)
        if try !query("PRAGMA table_info(machines)").contains(where: { $0["name"]?.string == "version" }) {
            try query("ALTER TABLE machines ADD COLUMN version TEXT")
        }
        try query("""
        CREATE TABLE IF NOT EXISTS machine_commands (
        id INTEGER PRIMARY KEY, update_id INTEGER UNIQUE NOT NULL, machine TEXT NOT NULL, text TEXT NOT NULL, received REAL NOT NULL)
        """)
        if try !query("PRAGMA table_info(machine_commands)").contains(where: { $0["name"]?.string == "main_chat" }) {
            try query("ALTER TABLE machine_commands ADD COLUMN main_chat INTEGER NOT NULL DEFAULT 0")
        }
        try query("CREATE TABLE IF NOT EXISTS outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, created REAL NOT NULL, kind TEXT, message TEXT NOT NULL)")
        let updateColumns = try query("PRAGMA table_info(update_runs)").compactMap { $0["name"]?.string }
        if !updateColumns.contains("dry_run") {
            try query("ALTER TABLE update_runs ADD COLUMN dry_run INTEGER")
        }
    }
    func insertHealth(_ values: [String: SQLValue]) throws {
        // Column names come only from the collector, never user input.
        let keys = values.keys.sorted()
        guard keys.allSatisfy({ $0.range(of: "^[a-z_0-9]+$", options: .regularExpression) != nil }) else {
            throw VitalsError("Invalid health column")
        }
        try query("INSERT INTO health_checks (\(keys.joined(separator: ","))) VALUES (\(keys.map { _ in "?" }.joined(separator: ",")))", keys.map { values[$0]! })
    }
}
