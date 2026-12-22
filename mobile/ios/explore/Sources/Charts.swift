import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// What the agent on a device measures.
public enum UsageChart: CaseIterable, Sendable {
    case cpu, memory, disk

    public var title: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "Memory"
        case .disk: "Disk (average)"
        }
    }

    var type: String {
        switch self {
        case .cpu: "sysmon.cpu"
        case .memory: "sysmon.memory"
        case .disk: "sysmon.disk"
        }
    }

    var metric: String {
        switch self {
        case .cpu: "cpu.usage_percent"
        case .memory: "memory.used_percent"
        case .disk: "disk.used_percent"
        }
    }

    /// Nil when there is nothing to draw.
    public func chart(_ rows: [SRQLRow], _ formats: Formats) -> LineChart? {
        LineChart(lines: [("", points(rows))], unit: "%", formats)
    }
}

/// What goes through an interface. Its counters have other names on other devices.
public enum TrafficChart {
    /// What comes in, and what goes out. The first name with rows counts.
    private static let received = ["ifHCInOctets", "ifInOctets", "network.bytes_recv"]
    private static let sent = ["ifHCOutOctets", "ifOutOctets", "network.bytes_sent"]
    static let names = zip(received, sent).flatMap { [$0, $1] }

    public static func chart(_ rows: [SRQLRow], _ formats: Formats) -> LineChart? {
        let rowsByName = Dictionary(grouping: rows) { $0.text("series") ?? "" }
        let lines = [("In", received), ("Out", sent)].map { name, counters in
            let rows = counters.lazy.compactMap { rowsByName[$0] }.first ?? []
            // From bytes to millions of bits.
            return (name: name, points: points(rows) { $0 * 8 / 1e6 })
        }
        return LineChart(lines: lines, unit: "Mbit/s", formats)
    }
}

extension LineChart {
    /// The answer to a query with `bucket:`, with a line for each series. Nil when there is nothing to draw.
    init?(buckets rows: [SRQLRow], _ formats: Formats) {
        guard rows.contains(where: { $0.time("timestamp") != nil && $0["value"] != nil }) else { return nil }
        let rowsByName = Dictionary(grouping: rows) { $0.text("series") ?? "" }
        self.init(
            lines: rowsByName.keys.sorted().map { (name: $0, points: points(rowsByName[$0] ?? [])) }, unit: nil,
            formats)
    }
}

/// From the oldest to the newest. A row without a value is a gap.
private func points(_ rows: [SRQLRow], _ convert: (Double) -> Double = { $0 }) -> [SeriesPoint] {
    rows.compactMap { row in
        row.time("timestamp").map { SeriesPoint(time: $0, value: row.number("value").map(convert)) }
    }
    .sorted { $0.time < $1.time }
}
