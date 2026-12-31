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
            header(dashboard)
            if let command = dashboard.command { CommandRow(command: command) }
            if dashboard.newVersion != nil || dashboard.updateFailure != nil || model.updating || model.updateMessage != nil { updateRow }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
                MetricChart(name: "CPU", metric: .cpu, color: .blue, unit: "%", top: 100, model: model)
                MetricChart(name: "Memory", metric: .memory, color: .purple, unit: "%", top: 100, model: model)
                MetricChart(name: "Chip temperature", metric: .temperature, color: Heat(model.sample[.temperature] ?? 0).color, unit: " °C", top: 110, model: model)
                MetricChart(name: "Network, MB/s", metric: .received, sent: .sent, color: .teal, unit: "", top: nil, model: model)
            }
            if !dashboard.temperatures.isEmpty { TemperatureTable(temperatures: dashboard.temperatures).card() }
            VStack(spacing: 8) {
                ForEach(dashboard.rows, id: \.name) { row in
                    HStack {
                        Text(row.name).foregroundStyle(.secondary)
                        Spacer()
                        Text(row.value).fontWeight(.medium).monospacedDigit().foregroundStyle(row.good.map { $0 ? Heat.cool.color : Heat.severe.color } ?? .primary)
                    }
                }
            }
            .card()
            footer(dashboard)
        }
        .padding(16)
        .frame(width: 420)
    }

    private func header(_ dashboard: Dashboard) -> some View {
        let color: Color
        switch dashboard.state {
        case .ok: color = .green
        case .update: color = .blue
        case .alert: color = dashboard.critical ? .red : .orange
        case .stopped: color = .gray
        }
        return HStack(spacing: 12) {
            if let herd = NSImage(named: "herd-\(dashboard.state.rawValue)") {
                Image(nsImage: herd).resizable().frame(width: 44, height: 44).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                let title = Text(dashboard.title).font(.title3.bold())
                if dashboard.state == .stopped {
                    CopyableError(text: "\(dashboard.title). \(dashboard.detail)", label: title + Text("\n\(dashboard.detail)").foregroundColor(.secondary))
                } else {
                    title
                    if dashboard.state == .alert {
                        ForEach(dashboard.detail.components(separatedBy: "\n"), id: \.self) { CopyableError(text: $0) }
                    } else {
                        Text(dashboard.detail).foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
        }
        .card(color.opacity(0.16))
    }

    private func footer(_ dashboard: Dashboard) -> some View {
        // The baseline of the text matches the one of the buttons.
        HStack(alignment: .firstTextBaseline) {
            Text("UI \(dashboard.ui) · Jobs \(dashboard.jobs)")
                .fontWeight(dashboard.ui == dashboard.jobs ? .regular : .semibold)
                .foregroundStyle(dashboard.ui == dashboard.jobs ? .secondary : Heat.hot.color)
                .lineLimit(1)
                .help(dashboard.ui == dashboard.jobs ? "The versions of this window and of the background jobs"
                      : "This window and the background jobs run different versions. This resolves itself within a few minutes. If it stays, run herd install in Terminal.")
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

    private var updateRow: some View {
        HStack {
            if model.updating { Text("Updating. This can wait for a running update.") }
            else if let error = model.dashboard.updateBlock ?? model.dashboard.updateFailure ?? model.updateMessage { CopyableError(text: error) }
            else { Text("Version \(model.dashboard.newVersion ?? "") is ready").fontWeight(.medium) }
            Spacer()
            if model.updating { ProgressView().controlSize(.small) }
            else if model.dashboard.newVersion != nil {
                Button("Update and restart") { model.update() }.buttonStyle(.borderedProminent).disabled(model.dashboard.updateBlock != nil)
            }
        }
        .card(Color.blue.opacity(0.12))
    }
}

private extension View {
    func card(_ color: Color = .primary.opacity(0.06)) -> some View {
        padding(10).frame(maxWidth: .infinity, alignment: .leading).background(color, in: RoundedRectangle(cornerRadius: 10))
    }
}

private extension Heat {
    /// The system's yellow and green are too pale for text on a light window.
    var color: Color {
        let (light, dark): (NSColor, NSColor)
        switch self {
        case .cool: (light, dark) = (NSColor(srgbRed: 0.05, green: 0.42, blue: 0.16, alpha: 1), .systemGreen)
        case .warm: (light, dark) = (NSColor(srgbRed: 0.45, green: 0.35, blue: 0, alpha: 1), .systemYellow)
        case .hot: (light, dark) = (NSColor(srgbRed: 0.66, green: 0.27, blue: 0, alpha: 1), .systemOrange)
        case .severe: (light, dark) = (NSColor(srgbRed: 0.72, green: 0.05, blue: 0.08, alpha: 1), NSColor(srgbRed: 1, green: 0.42, blue: 0.39, alpha: 1))
        }
        return Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }
}

/// Each part's hottest sensor, coloured by how hot it is.
private struct TemperatureTable: View {
    let temperatures: [Temperature]

    var body: some View {
        VStack(spacing: 8) {
            row(Text("").accessibilityHidden(true), ["Now", "5m", "15m"].map { Text($0).foregroundColor(.secondary) }).font(.caption.weight(.medium))
            ForEach(temperatures, id: \.name) { part in
                row(Text(part.name), [value(part.now).fontWeight(.semibold), value(part.five), value(part.fifteen)])
                    .accessibilityElement(children: .combine)
            }
        }
    }
    private func row(_ name: some View, _ values: [Text]) -> some View {
        HStack(spacing: 0) {
            name.frame(maxWidth: .infinity, alignment: .leading)
            ForEach(values.indices, id: \.self) { values[$0].monospacedDigit().frame(width: 76, alignment: .trailing) }
        }
    }
    private func value(_ celsius: Double?) -> Text {
        guard let celsius else { return Text("–").foregroundColor(.secondary) }
        return Text("\(Int(celsius)) °C").foregroundColor(Heat(celsius).color)
    }
}

/// Puts text on the clipboard, and says so for two seconds.
private struct CopyButton<Label: View>: View {
    let text: String
    @ViewBuilder let label: (_ copied: Bool) -> Label
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            copied = NSPasteboard.general.setString(text, forType: .string)
            Task { try? await Task.sleep(for: .seconds(2)); copied = false }
        } label: { label(copied) }
    }
}

/// An error that a click copies.
private struct CopyableError: View {
    let text: String
    /// Shown instead of plain `text`.
    var label: Text?

    var body: some View {
        CopyButton(text: text) { copied in
            (label ?? Text(text))
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(copied ? 0.15 : 1)
                .contentShape(Rectangle())
                .overlay(alignment: .leading) { if copied { Text("Copied to clipboard").fontWeight(.semibold) } }
                .accessibilityLabel(copied ? "Copied to clipboard" : text)
        }
        .buttonStyle(.plain)
        .help("Click to copy")
        .accessibilityHint("Copies this text")
    }
}

/// A command to paste in Terminal. This app never runs it, because GPG may need the terminal.
private struct CommandRow: View {
    let command: String

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text("Run in Terminal").font(.caption).foregroundStyle(.secondary)
                Text(command).font(.callout.monospaced()).textSelection(.enabled)
            }
            Spacer()
            CopyButton(text: command) { copied in
                Text(copied ? "Copied" : "Copy").accessibilityLabel(copied ? "Copied" : "Copy the command")
            }
        }
        .card()
    }
}

/// One metric, or traffic in both directions: its value now, and one point a minute for the last hour.
private struct MetricChart: View {
    let name: String
    let metric: MonitorMetric
    var sent: MonitorMetric?
    let color: Color
    let unit: String
    let top: Double?
    @ObservedObject var model: AppModel
    @State private var hovered: Date?

    private struct Series: Identifiable { let id: MonitorMetric; let arrow, spoken: String; let color: Color }
    private var series: [Series] {
        guard let sent else { return [Series(id: metric, arrow: "", spoken: "", color: color)] }
        return [Series(id: metric, arrow: "↓ ", spoken: "Received ", color: color), Series(id: sent, arrow: "↑ ", spoken: "Sent ", color: .orange)]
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
                .font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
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
                            .foregroundStyle(series.color.opacity(0.15))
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
            .frame(height: 48)
            .accessibilityLabel("\(name), last 60 minutes")
        }
        .card()
    }
}
#endif
