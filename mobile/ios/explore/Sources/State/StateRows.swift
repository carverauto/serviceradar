import Foundation
import ServiceRadarCore
import ServiceRadarDashboards

/// What an alert says about itself, for Home, the tab Alerts and its own page.
extension Alert {
    public enum Level: Int, Comparable, Sendable {
        case info, warning, critical
        public static func < (left: Self, right: Self) -> Bool { left.rawValue < right.rawValue }
    }

    public var level: Level {
        switch row.text("severity") {
        case "emergency", "critical": .critical
        case "warning": .warning
        default: .info
        }
    }

    public var severityWord: String { severity.word }
    public var raisedAt: Date? { row.time("triggered_at") }
    public var escalatedAt: Date? { row.time("escalated_at") }
    public var acknowledgedAt: Date? { row.time("acknowledged_at") }
    public var acknowledgedBy: String? { row.text("acknowledged_by") }
    public var resolvedAt: Date? { row.time("resolved_at") }
    public var resolvedBy: String? { row.text("resolved_by") }
    public var notifications: Int { Int(row.integer("notification_count") ?? 0) }
    public var lastNotificationAt: Date? { row.time("last_notification_at") }

    /// Nobody has it, and somebody is to be told.
    public func waits(at now: Date) -> Bool { isOpen && !isSnoozed(at: now) }
    /// Nobody told that it is over.
    public var isUnresolved: Bool { isOpen || status == .acknowledged }
    public func isSnoozed(at now: Date) -> Bool { snoozedUntil(now: now) != nil }

    /// The measurement that raised it. Nil for the reply time, which every device has.
    public var metric: String? { row.text("metric_name").flatMap { AlertRow.replyMetrics.contains($0) ? nil : $0 } }
    public var metricValue: Double? { row.number("metric_value") }

    /// The value and whether more than it is a fault.
    public var limit: (value: Double, isAbove: Bool)? {
        guard let value = row.number("threshold_value") else { return nil }
        return (value, !(row.text("comparison") ?? "").hasPrefix("less"))
    }

    /// The first line of what it says beyond its title.
    public var summary: String? {
        row.text("description").flatMap(firstLine).flatMap {
            $0.lowercased().hasPrefix(title.lowercased()) || title.lowercased().hasPrefix($0.lowercased()) ? nil : $0
        }
    }
}

enum AlertRow {
    static let replyMetrics = ["icmp_response_time_ns", "sweep.host.icmp_response_time_ns"]
}

/// What a device says about where it is and whether it answers.
public struct DeviceState: Equatable, Sendable {
    public let uid: String
    public let name: String
    public let type: String?
    public let site: String?
    public let address: String?
    public let isOffline: Bool
    /// Since when it answers or does not.
    public let changedAt: Date?
    public let lastSeen: Date?

    /// Nil for a row without an ID.
    public init?(_ row: SRQLRow) {
        guard let uid = row.text("uid") else { return nil }
        self.uid = uid
        name = row.first("name", "hostname", "ip") ?? uid
        type = row.first("type", "device_type")
        site = row.object("tags").text("site")
        address = row.text("ip")
        isOffline = row.text("availability_state") == "unavailable"
        changedAt = row.time("availability_changed_at")
        lastSeen = row.time("last_seen_time")
    }

    /// "Switch, 192.0.2.2, last seen 11:42"
    public func detail(_ context: RowContext) -> String {
        [type, address == name ? nil : address, lastSeen.map { "last seen \(context.moment($0))" }]
            .compactMap(\.self).joined(separator: ", ")
    }
}

/// The devices by whether they answer.
public struct DeviceCounts: Equatable, Sendable {
    public let online: Int
    public let offline: Int
    public let unknown: Int
    public var all: Int { online + offline + unknown }

    public init(_ rows: [SRQLRow]) {
        let counts = Counted.read(rows, "availability", of: "devices")
        func count(_ name: String) -> Int { counts.reduce(0) { $0 + ($1.name == name ? $1.count : 0) } }
        (online, offline) = (count("available"), count("unavailable"))
        unknown = counts.reduce(0) { $0 + $1.count } - online - offline
    }

    /// "12 of 31 devices are offline at Porto". Nil when none is.
    public func offlineText(at site: String, _ formats: Formats) -> String? {
        guard offline > 0 else { return nil }
        return "\(formats.count(offline)) of \(formats.count(all)) devices \(isOrAre(offline)) offline at \(site)"
    }
}

/// A line of an answer that counts.
public struct Counted: Equatable, Sendable {
    /// Nil for the rows that have no value there.
    public let name: String?
    public let count: Int

    public init(name: String?, count: Int) {
        self.name = name
        self.count = count
    }

    /// The server puts the rows without a value into the group "Unknown".
    public static func read(_ rows: [SRQLRow], _ group: String, of what: String) -> [Self] {
        rows.compactMap { row in
            let row = row.counted
            guard let count = row.integer(what), count > 0 else { return nil }
            let name = row.text(group)
            return Self(name: name == "Unknown" ? nil : name, count: Int(count))
        }
    }

    /// The severities of the answer to `alertsBySeverity`, whatever their status.
    public static func levels(_ rows: [SRQLRow]) -> [Alert.Level: Int] {
        var counts: [Alert.Level: Int] = [:]
        for row in rows.map(\.counted) { counts[Alert(row).level, default: 0] += Int(row.integer("alerts") ?? 0) }
        return counts
    }
}

/// A line of the logs around an alert.
public struct LogLine: Equatable, Identifiable, Sendable {
    public enum Level: Sendable { case error, warning, other }

    public let id: String
    public let at: Date
    public let text: String
    public let source: String?
    public let level: Level
    /// "Error". Nil for a line that is no trouble.
    public let word: String?
    public let row: SRQLRow

    public init?(_ row: SRQLRow) {
        guard let at = row.time("timestamp"), let text = row.text("body").flatMap(firstLine) else { return nil }
        self.at = at
        self.text = text
        self.row = row
        id = row.text("id") ?? "\(at.timeIntervalSince1970) \(text)"
        source = row.first("service_name", "source")
        let mark = Mark.log(row)
        level =
            switch mark.severity {
            case .critical: .error
            case .warning: .warning
            default: .other
            }
        word = level == .other ? nil : mark.word
    }
}

/// The values of a query with `bucket:`, from the oldest to the newest.
func measured(_ rows: [SRQLRow]) -> [(at: Date, value: Double)] {
    rows.compactMap { row in
        guard let at = row.time("timestamp"), let value = row.number("value") else { return nil }
        return (at, value)
    }
    .sorted { $0.0 < $1.0 }
}

extension SRQLRow {
    /// The rows of an answer that counts are objects under the only column.
    var counted: SRQLRow { self["payload"] == nil ? self : object("payload") }
}

extension RowContext {
    /// As `Formats.moment`.
    public func moment(_ at: Date) -> String { formats.moment(at, now: now) }
    /// As `Formats.point`.
    public func point(_ at: Date) -> String { formats.point(at, now: now) }
}
