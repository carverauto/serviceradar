import Foundation

/// The queries behind Home, the tab Alerts and the page of an alert. No one asks for all devices or all alerts.
extension PartQuery {
    private static let open = "status:(pending,escalated,acknowledged)"

    // MARK: Home

    public static let devicesByAvailability = Self(
        #"in:devices stats:"count() as devices by availability""#, limit: 10)
    public static let devicesByType = Self(#"in:devices stats:"count() as devices by type" limit:20"#, limit: 20)
    /// The critical ones first.
    public static let allOpenAlerts = Self(
        "in:alerts \(open) sort:severity:asc,status:desc,triggered_at:desc limit:100", limit: 100)
    public static let lastAlerts = Self("in:alerts time:last_24h sort:triggered_at:desc,id:desc limit:50", limit: 50)
    public static let offlineBySite = Self(
        #"in:devices availability:unavailable stats:"count() as devices by tags.site" limit:100"#, limit: 100)

    /// At most ten devices.
    public static func devices(_ uids: [String]) -> Self {
        Self("in:devices uid:\(list(uids)) limit:10", limit: 10)
    }

    /// Of all sites when no site is named.
    public static func offlineDevices(at sites: [String] = []) -> Self {
        Self("in:devices availability:unavailable\(filter(sites)) sort:last_seen:desc limit:24", limit: 24)
    }

    /// The same devices as a list that goes on.
    public static func offlineList(at site: String) -> String {
        "in:devices availability:unavailable\(filter([site])) sort:last_seen:desc"
    }

    public static func offlineByType(at sites: [String] = []) -> Self {
        Self(
            "in:devices availability:unavailable\(filter(sites)) stats:\"count() as devices by type\" limit:20",
            limit: 20)
    }

    /// How many devices each of at most five sites has.
    public static func devicesBySite(_ sites: [String]) -> Self {
        Self("in:devices\(filter(sites)) stats:\"count() as devices by tags.site\" limit:5", limit: 5)
    }

    // MARK: Alerts

    public static let alertsBySeverity = Self(
        "in:alerts \(open) stats:\"count() as alerts by severity,status\" limit:20", limit: 20)
    public static let resolvedCount = Self(
        #"in:alerts status:resolved time:last_7d stats:"count() as alerts by status" limit:1"#, limit: 1)

    // MARK: The page of an alert

    public static func replyTimes(of uid: String, in time: AlertTime) -> Self {
        Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) metric_name:\(list(AlertRow.replyMetrics)) "
                + "time:\(time.range) bucket:\(time.bucket) agg:avg series:metric_name sort:timestamp:asc", limit: 500)
    }

    public static func metric(_ name: String, of uid: String, in time: AlertTime) -> Self {
        Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) metric_name:\(SRQLText.quoted(name)) "
                + "time:\(time.range) bucket:\(time.bucket) agg:avg sort:timestamp:asc", limit: 500)
    }

    public static func devicesByAvailability(at site: String) -> Self {
        Self("in:devices\(filter([site])) stats:\"count() as devices by availability\"", limit: 10)
    }

    public static func openAlerts(ofAny uids: [String]) -> Self {
        Self("in:alerts device_uid:\(list(uids)) \(open) sort:triggered_at:desc,id:desc limit:10", limit: 10)
    }

    public static func logs(ofAny uids: [String], in time: AlertTime) -> Self {
        Self("in:logs device_id:\(list(uids)) time:\(time.range) sort:timestamp:desc limit:50", limit: 50)
    }

    /// The same lines as a list that goes on.
    public static func logsList(ofAny uids: [String], in time: AlertTime) -> String {
        "in:logs device_id:\(list(uids)) time:\(time.range) sort:timestamp:desc"
    }

    private static func filter(_ sites: [String]) -> String { sites.isEmpty ? "" : " tags.site:\(list(sites))" }

    private static func list(_ values: [String]) -> String {
        "(\(values.map(SRQLText.quoted).joined(separator: ",")))"
    }
}

/// The time that the page of an alert is about, in whole minutes: from half an hour before it was raised until now, or until a
/// quarter of an hour after it was resolved.
public struct AlertTime: Equatable, Sendable {
    public let start: Date
    public let end: Date

    public init(raised: Date, resolved: Date?, now: Date) {
        start = Self.minute(raised - 1800)
        end = max(start + 60, Self.minute(min(now, resolved.map { $0 + 900 } ?? now)))
    }

    private static func minute(_ at: Date) -> Date {
        Date(timeIntervalSince1970: (at.timeIntervalSince1970 / 60).rounded(.down) * 60)
    }

    /// Whether a point is near enough to the end to be the value there.
    func isNow(_ at: Date) -> Bool { end.timeIntervalSince(at) <= 3 * step }

    /// The length of one point of a drawing, so that all of them fit into one answer.
    public var step: TimeInterval { steps.seconds }
    var bucket: String { steps.word }
    var range: String { "[\(start.formatted(.iso8601)),\(end.formatted(.iso8601))]" }

    private var steps: (word: String, seconds: TimeInterval) {
        switch end.timeIntervalSince(start) / 3600 {
        case ...3: ("1m", 60)
        case ...12: ("5m", 300)
        case ...48: ("15m", 900)
        case ...336: ("1h", 3600)
        default: ("6h", 21600)
        }
    }
}
