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

    /// `at` is the time of the row that led to the trace.
    public static func trace(_ id: String, at: Date?) -> Self {
        Self("in:otel_trace_summaries trace_id:\(SRQLText.quoted(id)) time:\(around(at, day))", limit: 1)
    }

    /// The spans of a trace, around the time of its summary, because the server reads less then.
    public static func spans(of id: String, near summary: SRQLRow?, at: Date?) -> Self {
        let time = summary?.time("timestamp").map { around($0, 3600) } ?? around(at, day)
        return Self(
            "in:otel_traces trace_id:\(SRQLText.quoted(id)) time:\(time) sort:start_time_unix_nano:asc", limit: 200)
    }
}

/// The query for the logs of a trace, with a time of the chips when one goes back far enough.
public func logsQuery(ofTrace id: String, near summary: SRQLRow?, at: Date?, now: Date) -> String {
    let time = summary?.time("timestamp") ?? at
    let days = time.map { now.timeIntervalSince($0) / day }
    let scope = ExploreQuery.Scope.trace(id)
    if let days, days >= 29 {
        return "in:\(ExploreList.logs.entity) \(scope.token) time:\(around(time, day)) \(ExploreList.logs.sort)"
    }
    var query = ExploreQuery(.logs, scope: scope)
    if let days, days < 6 { query.setTime(.last7Days) } else { query.setTime(.last30Days) }
    return query.text
}

/// In seconds. A trace can start long before a row of it.
private let day: TimeInterval = 24 * 3600

/// Queries have whole seconds. Without a time, as far back as the lists go.
private func around(_ at: Date?, _ seconds: TimeInterval) -> String {
    guard let at else { return TimeRange.last30Days.rawValue }
    let (start, end) = (at.addingTimeInterval(-seconds), at.addingTimeInterval(seconds))
    return "[\(start.formatted(.iso8601)),\(end.formatted(.iso8601))]"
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
