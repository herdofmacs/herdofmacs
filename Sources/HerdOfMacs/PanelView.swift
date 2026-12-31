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
            if let command = dashboard.command { CommandRow(command: command) }
            if dashboard.newVersion != nil || dashboard.updateFailure != nil || model.updating || model.updateMessage != nil { updateRow }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 18), GridItem(.flexible())], spacing: 14) {
                MetricChart(name: "CPU", metric: .cpu, unit: "%", top: 100, model: model)
                MetricChart(name: "Memory", metric: .memory, unit: "%", top: 100, model: model)
                MetricChart(name: "Chip temperature", metric: .temperature, unit: " °C", top: 110, model: model)
                MetricChart(name: "Network, MB/s", metric: .received, sent: .sent, unit: "", top: nil, model: model)
            }
            Divider()
            ForEach(dashboard.rows, id: \.name) { row in
                HStack { Text(row.name).foregroundStyle(.secondary); Spacer(); Text(row.value).monospacedDigit() }.font(.callout)
            }
            Divider()
            HStack {
                Text("HerdOfMacs \(model.version)").font(.caption).foregroundStyle(.secondary)
                Spacer()
                if let on = dashboard.tailscale {
                    Button("Tailscale \(on ? "On" : "Off")") { model.toggleTailscale() }
                        .help(on ? "herd turns Tailscale back on within a minute. Click to leave it off when it goes off."
                                 : "herd leaves Tailscale off when it goes off. Click to turn it back on by itself.")
                }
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
            Text(model.updating ? "Updating. This can wait for a running update."
                : model.dashboard.updateBlock ?? model.dashboard.updateFailure ?? model.updateMessage ?? "Version \(model.dashboard.newVersion ?? "") is ready")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            Spacer()
            if model.updating { ProgressView().controlSize(.small) }
            else if model.dashboard.newVersion != nil {
                Button("Update and restart") { model.update() }.buttonStyle(.borderedProminent).disabled(model.dashboard.updateBlock != nil)
            }
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
    }
}

/// A command to paste in Terminal. This app never runs it, because GPG may need the terminal.
private struct CommandRow: View {
    let command: String
    @State private var copied = false

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Run in Terminal").font(.caption).foregroundStyle(.secondary)
                Text(command).font(.callout.monospaced()).textSelection(.enabled)
            }
            Spacer()
            Button(copied ? "Copied" : "Copy") {
                NSPasteboard.general.clearContents()
                copied = NSPasteboard.general.setString(command, forType: .string)
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            }
            .accessibilityLabel(copied ? "Copied" : "Copy the command")
        }
        .padding(8)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(.separator))
    }
}

/// One metric, or traffic in both directions: its value now, and one point a minute for the last hour.
private struct MetricChart: View {
    let name: String
    let metric: MonitorMetric
    var sent: MonitorMetric?
    let unit: String
    let top: Double?
    @ObservedObject var model: AppModel
    @State private var hovered: Date?

    private struct Series: Identifiable { let id: MonitorMetric; let arrow, spoken: String; let color: Color }
    private var series: [Series] {
        guard let sent else { return [Series(id: metric, arrow: "", spoken: "", color: .blue)] }
        return [Series(id: metric, arrow: "↓ ", spoken: "Received ", color: .blue), Series(id: sent, arrow: "↑ ", spoken: "Sent ", color: .orange)]
    }
    private func text(_ value: Double?) -> String { value.map { String(format: top == nil ? "%.1f" : "%.0f", $0) + unit } ?? "–" }

    var body: some View {
        let minutes = model.dashboard.minutes.filter { $0.values[metric] != nil }
        let selected = hovered.flatMap { date in minutes.min { abs($0.start.timeIntervalSince(date)) < abs($1.start.timeIntervalSince(date)) } }
        let highest = minutes.flatMap { minute in series.compactMap { minute.values[$0.id]?.mean } }.max() ?? 0
        let now = series.map { line in (line, text(selected.map { $0.values[line.id]?.mean } ?? model.sample[line.id])) }
        let end = Date()
        VStack(alignment: .leading, spacing: 2) {
            Text(selected.map { minute in
                "\(minute.start.formatted(date: .omitted, time: .shortened)), peak " + series.map { $0.arrow + text(minute.values[$0.id]?.peak) }.joined(separator: " ")
            } ?? name)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack(spacing: 10) {
                ForEach(now, id: \.0.id) { series, value in
                    (Text(series.arrow).foregroundColor(series.color) + Text(value)).accessibilityLabel(series.spoken + value)
                }
            }
            .font(.title2.weight(.semibold)).monospacedDigit().lineLimit(1)
            Chart {
                ForEach(series) { series in
                    ForEach(minutes.filter { $0.values[series.id] != nil }, id: \.start) { minute in
                        let mean = minute.values[series.id]?.mean ?? 0
                        AreaMark(x: .value("Time", minute.start), y: .value(name, mean), series: .value("Series", series.id.rawValue), stacking: .unstacked)
                            .foregroundStyle(series.color.opacity(0.12))
                        LineMark(x: .value("Time", minute.start), y: .value(name, mean), series: .value("Series", series.id.rawValue))
                            .foregroundStyle(series.color).lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                    }
                }
                if let selected {
                    RuleMark(x: .value("Time", selected.start)).foregroundStyle(Color.secondary.opacity(0.5))
                }
            }
            .chartXScale(domain: end.addingTimeInterval(-3600)...end)
            .chartYScale(domain: 0...(top ?? max(1, highest * 1.2)))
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
