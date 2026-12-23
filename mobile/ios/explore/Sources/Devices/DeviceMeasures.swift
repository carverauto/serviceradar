import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What the page of a device can draw over time.
public enum DeviceMeasure: Hashable, Sendable {
    case reply
    /// From the agent on the device.
    case usage(UsageChart)

    public static let all: [Self] = [.reply] + UsageChart.allCases.map(Self.usage)

    public var title: String {
        switch self {
        case .reply: "Reply time"
        case .usage(let chart): chart.title
        }
    }

    public var unit: String { if case .reply = self { "ms" } else { "%" } }

    /// From the oldest to the newest. `rows` are the answer to `PartQuery.replies` or `PartQuery.usage`.
    public func samples(_ rows: [SRQLRow]) -> [Sample] {
        switch self {
        case .reply: AlertFacts.replies(rows)
        case .usage(let chart): AlertFacts.values(rows.filter { $0.text("series") == chart.metric })
        }
    }

    /// "2.3 ms" or "51.5%"
    public func text(_ value: Double) -> String {
        "\(numberText((value * 10).rounded() / 10))\(self == .reply ? " ms" : "%")"
    }

    /// What an alert is about. Nil for a metric that the page of a device does not draw.
    public init?(_ alert: Alert) {
        guard let metric = alert.row.text("metric_name") else { return nil }
        if AlertRow.replyMetrics.contains(metric) {
            self = .reply
        } else if let chart = UsageChart.allCases.first(where: { $0.metric == metric }) {
            self = .usage(chart)
        } else {
            return nil
        }
    }

    /// The measurement at a moment, or the last one. Nil when there was none then.
    public static func sample(at moment: Date?, in samples: [Sample], _ range: TimeRange) -> Sample? {
        let known = samples.filter { $0.value != nil }
        guard let moment else { return known.last }
        let step = ValueChart.step(of: known, bucket: range.step.seconds)
        let nearest = known.min { abs($0.at.timeIntervalSince(moment)) < abs($1.at.timeIntervalSince(moment)) }
        return nearest.flatMap { abs($0.at.timeIntervalSince(moment)) <= step / 2 ? $0 : nil }
    }
}

extension TimeRange {
    /// "24 hours"
    public var words: String {
        switch self {
        case .lastHour: "1 hour"
        case .last6Hours: "6 hours"
        case .last24Hours: "24 hours"
        case .last7Days: "7 days"
        case .last30Days: "30 days"
        }
    }
}
