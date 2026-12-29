import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Pushes CPU readings to an ntfy topic for a phone widget. The topic works
/// like a password: errors must never contain it or the URL.
struct Ntfy {
    static let interval: TimeInterval = 600
    // Checks run about once a minute; half a run early keeps jitter from adding a run.
    static let tolerance: TimeInterval = 30
    static let timeout: TimeInterval = 10
    let topic: String
    let stateFile: URL
    var session = Ntfy.defaultSession

    static var defaultSession: URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForResource = timeout
        return URLSession(configuration: config)
    }
    static func body(_ values: [String: SQLValue], now: Date) -> String {
        func decimal(_ value: Double?) -> String {
            value.map { String(format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "null"
        }
        let temperature = values["cpu_die_temp_max"]?.double
        let busy = values["cpu_idle_pct"]?.double.map { 100 - $0 }
        return "{\"t\":\(Int64(now.timeIntervalSince1970)),\"temp\":\(decimal(temperature)),\"cpu\":\(decimal(busy))}"
    }
    func isDue(_ now: Date) -> Bool {
        guard let last = Double(readText(stateFile).trimmingCharacters(in: .whitespacesAndNewlines)) else { return true }
        let elapsed = now.timeIntervalSince1970 - last
        return elapsed < 0 || elapsed >= Self.interval - Self.tolerance
    }
    func pushIfDue(_ values: [String: SQLValue], now: Date) async throws {
        guard isDue(now) else { return }
        var request = URLRequest(url: URL(string: "https://ntfy.sh/\(topic)")!)
        request.httpMethod = "POST"; request.timeoutInterval = Self.timeout
        request.httpBody = Data(Self.body(values, now: now).utf8)
        let response: URLResponse
        do { (_, response) = try await session.data(for: request) }
        catch { throw VitalsError("transport failed (\((error as NSError).code))") }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw VitalsError("HTTP \(status)") }
        try atomicWrite("\(Int64(now.timeIntervalSince1970))\n", to: stateFile)
    }
}
