import Foundation
import ServiceRadarDashboards

/// A device in a list.
public struct DeviceRow: Identifiable, Sendable {
    /// What a tap opens.
    public let source: ExploreRow
    public let standing: DeviceStanding
    public let name: String
    public let type: String?
    /// "Switch at Porto"
    public let detail: String?
    /// "17 min" for a device that is offline.
    public let value: String
    /// "since 11:43"
    public let below: String?
    public var id: String { source.id }

    /// `namesSite` when the title above the row does not have it.
    public init(_ source: ExploreRow, namesSite: Bool = true, _ context: RowContext) {
        let row = source.source
        let standing = DeviceStanding(row.text("availability_state"))
        let since = row.time("availability_changed_at")
        let length = since.map { lengthText(from: $0, to: context.now) }
        self.source = source
        self.standing = standing
        name = deviceName(row) ?? noValue
        type = row.text("device_type")
        detail = devicePlace(row, namesSite: namesSite)
        if standing == .offline {
            value = length ?? standing.rawValue
            below = since.map { "since \(context.point($0))" }
        } else {
            value = standing.rawValue
            below = length.map { "for \($0)" }
        }
    }
}

/// The devices of a list in one state, such as "Offline at Porto".
public struct DeviceGroup: Identifiable, Sendable {
    public let standing: DeviceStanding
    public let title: String
    public let rows: [DeviceRow]
    public var id: DeviceStanding { standing }

    /// The rows of a segment. `isWhole` when they are all of it, and can be put in order. `tally` is nil when the devices
    /// could not be counted.
    public static func groups(
        _ rows: [ExploreRow], isWhole: Bool, _ segment: DeviceSegment, at site: String?, _ tally: DeviceTally?,
        _ context: RowContext
    ) -> [DeviceGroup] {
        let site = site ?? (segment == .offline ? tally?.onlySiteOffline : nil)
        let ordered = isWhole ? ordered(rows, segment) : rows
        let byStanding = Dictionary(grouping: ordered) { DeviceStanding($0.source.text("availability_state")) }
        return DeviceStanding.allCases.compactMap { standing in
            byStanding[standing].map { rows in
                DeviceGroup(
                    standing: standing, title: site.map { "\(standing.rawValue) at \($0)" } ?? standing.rawValue,
                    rows: rows.map { DeviceRow($0, namesSite: site == nil, context) })
            }
        }
    }

    /// First those that failed first, or those that were seen last. The server knows no order by the change.
    private static func ordered(_ rows: [ExploreRow], _ segment: DeviceSegment) -> [ExploreRow] {
        switch segment {
        case .all: return rows
        case .offline:
            let keys = rows.map { row in
                (row.source.time("availability_changed_at") ?? .distantFuture, deviceName(row.source) ?? "", row)
            }
            return keys.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
        case .unknown:
            let keys = rows.enumerated().map { ($1.source.time("last_seen_time") ?? .distantPast, $0, $1) }
            return keys.sorted { ($1.0, $0.1) < ($0.0, $1.1) }.map(\.2)
        }
    }
}

/// The name without the domain behind it: `core-sw-01`, and not `core-sw-01.example.com`.
func deviceName(_ row: SRQLRow) -> String? {
    if let name = row.text("name"), row.text("hostname")?.hasPrefix("\(name).") == true { return name }
    return row.first("hostname", "name", "ip", "uid")
}

/// "Switch at Porto". Nil when neither is known.
func devicePlace(_ row: SRQLRow, namesSite: Bool = true) -> String? {
    let site = namesSite ? row.object("tags").text("site") : nil
    let text = [row.text("device_type"), site.map { "at \($0)" }].compactMap(\.self).joined(separator: " ")
    return text.isEmpty ? nil : capitalized(text)
}
