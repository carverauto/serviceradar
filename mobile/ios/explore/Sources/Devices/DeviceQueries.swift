import Foundation
import ServiceRadarDashboards

/// What the tab Devices and the page of a device ask. `contracts/mobile/page_queries.json` has the same texts.
extension PartQuery {
    // MARK: The list

    /// The server gives no more groups at once.
    static let mostSiteGroups = 500

    /// The states with the fewest devices come first, so that only sites without trouble can be missing.
    public static let devicesBySiteAndState = Self(
        #"in:devices stats:"count() as devices by tags.site,availability" "#
            + "sort:availability:desc,devices:desc limit:\(mostSiteGroups)", limit: mostSiteGroups)

    /// By name. The server puts the devices without a hostname last, so they need an order of their own. No two devices
    /// have the same place, so that no page repeats or misses one.
    private static let byName = "sort:hostname:asc,ip:asc,uid:asc"

    /// One segment of all devices, or of those at a site.
    public static func devices(_ segment: DeviceSegment, at site: String?) -> String {
        let place = site.map { " tags.site:(\(SRQLText.quoted($0)))" } ?? ""
        return switch segment {
        case .online: "in:devices availability:available\(place) \(byName)"
        case .offline: "in:devices availability:unavailable\(place) sort:last_seen:desc"
        case .all: "in:devices\(place) \(byName)"
        }
    }

    // MARK: A device

    /// With more changes than this, the time before the last one is unknown.
    static let mostChanges = 100

    public static func changes(of uid: String) -> Self {
        Self(
            "in:device_availability_history device_uid:\(SRQLText.quoted(uid)) time:last_7d sort:changed_at:desc "
                + "limit:\(mostChanges)", limit: mostChanges)
    }

    public static func lastLogs(of uid: String, in time: AlertTime) -> Self {
        Self("\(logsList(ofAny: [uid], in: time)) limit:5", limit: 5)
    }

    public static func replies(of uid: String, _ time: TimeRange) -> Self {
        measures(of: uid, "metric_name:\(names(AlertRow.replyMetrics))", time)
    }

    /// All that the agent on the device measures.
    public static func usage(of uid: String, _ time: TimeRange) -> Self {
        let charts = UsageChart.allCases
        return measures(
            of: uid, "metric_type:\(names(charts.map(\.type))) metric_name:\(names(charts.map(\.metric)))", time)
    }

    private static func measures(of uid: String, _ filter: String, _ time: TimeRange) -> Self {
        Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) \(filter) time:\(time.rawValue) "
                + "bucket:\(time.step.word) agg:avg series:metric_name sort:timestamp:desc", limit: RowList.mostRows)
    }

    // MARK: Ports

    /// With more ports than this, the app does not know them all.
    static let mostPorts = 200

    public static func ports(of uid: String) -> Self {
        Self(
            "in:interfaces device_id:\(SRQLText.quoted(uid)) latest:true sort:if_index:asc limit:\(mostPorts)",
            limit: mostPorts)
    }

    /// Page by page, for a device with more.
    public static func ports(of uid: String, _ choice: PortChoice) -> Self {
        Self(
            "in:interfaces device_id:\(SRQLText.quoted(uid)) latest:true\(choice.filter) sort:if_index:asc",
            limit: mostPorts)
    }

    public static func received(byPortsOf uid: String) -> Self {
        rates(["ifHCInOctets", "ifInOctets"], of: uid, "time:last_30m bucket:15m")
    }

    public static func sent(byPortsOf uid: String) -> Self {
        rates(["ifHCOutOctets", "ifOutOctets"], of: uid, "time:last_30m bucket:15m")
    }

    public static func errors(ofPortsOf uid: String) -> Self {
        rates(["ifInErrors", "ifOutErrors"], of: uid, "time:last_1h bucket:1h")
    }

    /// In a second, by the number of the port.
    private static func rates(_ metrics: [String], of uid: String, _ time: String) -> Self {
        Self(
            "in:timeseries_metrics device_id:\(SRQLText.quoted(uid)) metric_name:\(names(metrics)) \(time) agg:rate "
                + "series:if_index sort:timestamp:desc", limit: RowList.mostRows)
    }

    private static func names(_ values: [String]) -> String {
        "(\(values.map(SRQLText.quoted).joined(separator: ",")))"
    }

    // MARK: Cameras

    public static let camerasByState = Self(
        #"in:camera_sources stats:"count() as cameras by availability_status" limit:20"#, limit: 20)
}

extension AlertTime {
    /// Around the time when a device stopped: from half an hour before it until half an hour after it, or until now.
    public init(stopped: Date, now: Date) {
        self.init(raised: stopped, resolved: stopped + 900, now: now)
    }
}

extension TimeRange {
    /// One point of a chart of measures, so that all of them fit into one answer.
    public var step: (word: String, seconds: TimeInterval) {
        switch self {
        case .lastHour: ("1m", 60)
        case .last6Hours: ("5m", 300)
        case .last24Hours: ("15m", 900)
        case .last7Days: ("2h", 7200)
        case .last30Days: ("6h", 21600)
        }
    }

    public var length: TimeInterval {
        switch self {
        case .lastHour: 3600
        case .last6Hours: 21600
        case .last24Hours: 86400
        case .last7Days: 604_800
        case .last30Days: 2_592_000
        }
    }
}
