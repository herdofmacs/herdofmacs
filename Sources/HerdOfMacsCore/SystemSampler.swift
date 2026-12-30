import Foundation
#if os(macOS)
import IOKit.ps
#endif

/// The raw values name the columns of `metric_minutes`, so they never change.
package enum MonitorMetric: String, CaseIterable, Sendable { case cpu, memory, temperature, insideCase = "inside_case", received = "network", sent = "network_sent" }
/// CPU and memory in percent, temperature in °C, network traffic in MB/s.
package typealias MetricSample = [MonitorMetric: Double]

/// Reads the Mac's counters directly, because the app does it every 3 seconds.
final class SystemSampler {
    private var cpu: (busy: Double, total: Double)?
    private var traffic: (received: UInt64, sent: UInt64, at: Date)?

    static func interval(onBattery: Bool, lowPower: Bool) -> TimeInterval { onBattery || lowPower ? 30 : 3 }

    #if os(macOS)
    static var interval: TimeInterval {
        let source = IOPSCopyPowerSourcesInfo().map { IOPSGetProvidingPowerSourceType($0.takeRetainedValue()).takeUnretainedValue() as String }
        return interval(onBattery: source == kIOPSBatteryPowerValue, lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled)
    }
    func read(now: Date = Date()) -> MetricSample {
        var sample = MetricSample()
        if let ticks = Self.cpuTicks() {
            if let cpu, ticks.total > cpu.total { sample[.cpu] = (ticks.busy - cpu.busy) / (ticks.total - cpu.total) * 100 }
            cpu = ticks
        }
        sample[.memory] = Self.memoryUsed()
        let temperatures = try? TemperatureSample.read()
        sample[.temperature] = temperatures?.cpu_die_max
        sample[.insideCase] = temperatures?.inside_case
        if let bytes = Self.networkBytes() {
            // Counters restart when an interface is removed.
            if let traffic, bytes.received >= traffic.received, bytes.sent >= traffic.sent, now > traffic.at {
                let seconds = now.timeIntervalSince(traffic.at)
                sample[.received] = Double(bytes.received - traffic.received) / seconds / 1_000_000
                sample[.sent] = Double(bytes.sent - traffic.sent) / seconds / 1_000_000
            }
            traffic = (bytes.received, bytes.sent, now)
        }
        return sample
    }
    private static func cpuTicks() -> (busy: Double, total: Double)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let (user, system, idle, nice) = info.cpu_ticks
        let busy = Double(user) + Double(system) + Double(nice)
        return (busy, busy + Double(idle))
    }
    /// The share Activity Monitor calls "Memory Used".
    private static func memoryUsed() -> Double? {
        var info = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard status == KERN_SUCCESS else { return nil }
        let pages = Double(info.internal_page_count) - Double(info.purgeable_count) + Double(info.wire_count) + Double(info.compressor_page_count)
        return pages * Double(sysconf(_SC_PAGESIZE)) / Double(ProcessInfo.processInfo.physicalMemory) * 100
    }
    /// Bytes received and sent on Ethernet and Wi-Fi. VPN traffic already passes through them.
    private static func networkBytes() -> (received: UInt64, sent: UInt64)? {
        var query = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0], size = 0
        guard sysctl(&query, 6, nil, &size, nil, 0) == 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&query, 6, &buffer, &size, nil, 0) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            var received: UInt64 = 0, sent: UInt64 = 0, offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                guard header.ifm_msglen > 0 else { break }
                if Int32(header.ifm_type) == RTM_IFINFO2, offset + MemoryLayout<if_msghdr2>.size <= size {
                    let message = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    var name = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
                    if if_indextoname(UInt32(message.ifm_index), &name) != nil, String(cString: name).hasPrefix("en") {
                        received += message.ifm_data.ifi_ibytes
                        sent += message.ifm_data.ifi_obytes
                    }
                }
                offset += Int(header.ifm_msglen)
            }
            return (received, sent)
        }
    }
    #else
    static var interval: TimeInterval { interval(onBattery: false, lowPower: false) }
    func read(now: Date = Date()) -> MetricSample { [:] }
    #endif
}

package struct MetricMinute: Sendable {
    package struct Value: Sendable { package let mean, peak: Double }
    package let start: Date
    package let values: [MonitorMetric: Value]

    init(start: Date, values: [MonitorMetric: Value]) { self.start = start; self.values = values }
    init(start: Date, samples: [MetricSample]) {
        self.start = start
        values = Dictionary(uniqueKeysWithValues: MonitorMetric.allCases.compactMap { metric in
            let numbers = samples.compactMap { $0[metric] }
            guard let peak = numbers.max() else { return nil }
            return (metric, Value(mean: numbers.reduce(0, +) / Double(numbers.count), peak: peak))
        })
    }
}

struct MinuteAggregator {
    private var start: Date?
    private var samples: [MetricSample] = []
    /// Returns the previous minute once a sample from a later one arrives.
    mutating func add(_ sample: MetricSample, at now: Date) -> MetricMinute? {
        let minute = Date(timeIntervalSince1970: (now.timeIntervalSince1970 / 60).rounded(.down) * 60)
        var finished: MetricMinute?
        if let start, start != minute { finished = MetricMinute(start: start, samples: samples); samples = [] }
        start = minute
        samples.append(sample)
        return finished
    }
}

extension Database {
    func insert(_ minute: MetricMinute) throws {
        let metrics = MonitorMetric.allCases
        let columns = metrics.flatMap { ["\($0.rawValue)_mean", "\($0.rawValue)_peak"] }
        let values = metrics.flatMap { metric -> [SQLValue] in
            minute.values[metric].map { [.number($0.mean), .number($0.peak)] } ?? [.null, .null]
        }
        try query("INSERT OR REPLACE INTO metric_minutes (minute,\(columns.joined(separator: ","))) VALUES (?\(String(repeating: ",?", count: columns.count)))",
                  [.number(minute.start.timeIntervalSince1970)] + values)
    }
    func minutes(since: Date) throws -> [MetricMinute] {
        try query("SELECT * FROM metric_minutes WHERE minute >= ? ORDER BY minute", [.number(since.timeIntervalSince1970)]).compactMap { row in
            guard let start = row["minute"]?.double else { return nil }
            return MetricMinute(start: Date(timeIntervalSince1970: start), values: Dictionary(uniqueKeysWithValues: MonitorMetric.allCases.compactMap { metric in
                guard let mean = row["\(metric.rawValue)_mean"]?.double, let peak = row["\(metric.rawValue)_peak"]?.double else { return nil }
                return (metric, .init(mean: mean, peak: peak))
            }))
        }
    }
}
