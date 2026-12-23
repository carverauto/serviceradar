import Foundation
import ServiceRadarDashboards

/// A query of a part of a detail screen, and how many rows it wants.
public struct PartQuery: Equatable, Sendable {
    public let text: String
    public let limit: Int

    init(_ text: String, limit: Int) {
        self.text = text
        self.limit = limit
    }

    // MARK: Device

    /// Also finds a device that was deleted or retired.
    public static func device(_ uid: String) -> Self {
        Self(
            "in:devices uid:\(SRQLText.quoted(uid)) include_deleted:true include_inactive:true include_retired:true",
            limit: 1)
    }

    public static func availability(of uid: String) -> Self {
        Self(
            "in:device_availability_history device_uid:\(SRQLText.quoted(uid)) time:last_7d sort:changed_at:desc",
            limit: 20)
    }

    public static func openAlerts(of uid: String) -> Self {
        Self(
            "in:alerts device_uid:\(SRQLText.quoted(uid)) status:(pending,escalated) time:last_30d "
                + ExploreList.alerts.sort, limit: 5)
    }

    public static func interfaces(of uid: String) -> Self {
        Self("in:interfaces device_id:\(SRQLText.quoted(uid)) latest:true sort:if_name:asc", limit: 100)
    }

    public static func cameras(of uid: String) -> Self {
        Self("in:camera_sources device_uid:\(SRQLText.quoted(uid)) sort:display_name:asc", limit: 20)
    }

    public static func usage(_ chart: UsageChart, of uid: String, _ time: TimeRange) -> Self {
        Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) metric_type:\"\(chart.type)\" "
                + "metric_name:\"\(chart.metric)\" time:\(time.rawValue) bucket:\(time.bucket) agg:avg "
                + "sort:timestamp:desc", limit: 400)
    }

    public static func traffic(ofInterface index: Int64, of uid: String, _ time: TimeRange) -> Self {
        let names = TrafficChart.names.map(SRQLText.quoted).joined(separator: ",")
        return Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) if_index:\(index) metric_name:(\(names)) "
                + "time:\(time.rawValue) bucket:\(time.bucket) agg:rate series:metric_name sort:timestamp:desc",
            limit: 1200)
    }

    // MARK: Other details

    public static func alert(_ id: String) -> Self { Self("in:alerts id:\(SRQLText.quoted(id))", limit: 1) }

    public static func trace(_ id: String) -> Self {
        Self("in:otel_trace_summaries trace_id:\(SRQLText.quoted(id)) time:last_7d", limit: 1)
    }

    /// The spans of a trace, around its time when that is known.
    public static func spans(of id: String, near summary: SRQLRow?) -> Self {
        let time = summary?.time("timestamp").map { at in
            // Queries have whole seconds.
            let (start, end) = (at.addingTimeInterval(-3600), at.addingTimeInterval(3600))
            return "[\(start.formatted(.iso8601)),\(end.formatted(.iso8601))]"
        }
        return Self(
            "in:otel_traces trace_id:\(SRQLText.quoted(id)) time:\(time ?? "last_7d") sort:start_time_unix_nano:asc",
            limit: 200)
    }
}

extension TimeRange {
    /// So long is one point of a chart, so that all of them fit into one answer.
    fileprivate var bucket: String {
        switch self {
        case .lastHour: "1m"
        case .last6Hours: "5m"
        case .last24Hours: "15m"
        case .last7Days: "1h"
        case .last30Days: "6h"
        }
    }
}
