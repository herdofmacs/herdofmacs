#if os(macOS)
import AppKit
import Charts
import HerdOfMacsCore
import SwiftUI

struct PanelView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        let dashboard = model.dashboard
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if let herd = NSImage(named: "herd-\(dashboard.state.rawValue)") {
                    Image(nsImage: herd).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(dashboard.title).font(.headline)
                    Text(dashboard.detail).font(.callout).foregroundStyle(.secondary)
                }
            }
            if dashboard.newVersion != nil || dashboard.updateFailure != nil || model.upgrading || model.upgradeMessage != nil { updateRow }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible())], spacing: 14) {
                MetricChart(name: "CPU", metric: .cpu, unit: "%", top: 100, model: model)
                MetricChart(name: "Memory", metric: .memory, unit: "%", top: 100, model: model)
                MetricChart(name: "CPU temperature", metric: .temperature, unit: " °C", top: 110, model: model)
                MetricChart(name: "Network down", metric: .network, unit: " MB/s", top: nil, model: model)
            }
            Divider()
            ForEach(dashboard.rows, id: \.name) { row in
                HStack { Text(row.name).foregroundStyle(.secondary); Spacer(); Text(row.value).monospacedDigit() }.font(.callout)
            }
            Divider()
            HStack {
                Text("HerdOfMacs \(model.version)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
                    .keyboardShortcut("q")
                    .help("Closes this window and stops its readings. Background jobs keep running.")
            }
        }
        .padding(16)
        .frame(width: 400)
    }

    private var updateRow: some View {
        HStack {
            Text(model.upgrading ? "Updating. This can wait for a running update."
                : model.dashboard.updateFailure ?? model.upgradeMessage ?? "Version \(model.dashboard.newVersion ?? "") is ready")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
            if model.upgrading { ProgressView().controlSize(.small) }
            else if model.dashboard.newVersion != nil { Button("Update and restart") { model.upgrade() }.buttonStyle(.borderedProminent) }
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
    }
}

/// One metric: its value now, and one point a minute for the last hour.
private struct MetricChart: View {
    let name: String
    let metric: MonitorMetric
    let unit: String
    let top: Double?
    @ObservedObject var model: AppModel
    @State private var hovered: Date?

    private struct Point: Identifiable { let id: Date; let mean, peak: Double }
    private func text(_ value: Double) -> String { String(format: top == nil ? "%.1f" : "%.0f", value) + unit }

    var body: some View {
        let points = model.dashboard.minutes.compactMap { minute in
            minute.values[metric].map { Point(id: minute.start, mean: $0.mean, peak: $0.peak) }
        }
        let selected = hovered.flatMap { date in points.min { abs($0.id.timeIntervalSince(date)) < abs($1.id.timeIntervalSince(date)) } }
        let end = Date()
        VStack(alignment: .leading, spacing: 2) {
            Text(selected.map { "\($0.id.formatted(date: .omitted, time: .shortened)), peak \(text($0.peak))" } ?? name)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            Text((selected?.mean ?? model.sample[metric]).map(text) ?? "–").font(.title2.weight(.semibold)).monospacedDigit()
            Chart(points) { point in
                AreaMark(x: .value("Time", point.id), y: .value(name, point.mean)).foregroundStyle(Color.blue.opacity(0.12))
                LineMark(x: .value("Time", point.id), y: .value(name, point.mean)).foregroundStyle(Color.blue).lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                if point.id == selected?.id {
                    RuleMark(x: .value("Time", point.id)).foregroundStyle(Color.secondary.opacity(0.5))
                }
            }
            .chartXScale(domain: end.addingTimeInterval(-3600)...end)
            .chartYScale(domain: 0...(top ?? max(1, (points.map(\.mean).max() ?? 0) * 1.2)))
            .chartXAxis(.hidden)
            .chartYAxis { AxisMarks(values: [0]) { _ in AxisGridLine() } }
            .chartOverlay { chart in
                GeometryReader { _ in
                    Rectangle().fill(.clear).contentShape(Rectangle()).onContinuousHover { phase in
                        if case .active(let location) = phase { hovered = chart.value(atX: location.x) } else { hovered = nil }
                    }
                }
            }
            .frame(height: 56)
            .accessibilityLabel("\(name), last 60 minutes")
        }
    }
}
#endif
