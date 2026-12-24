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
    /// "17 min" for a device that is offline, among others that are.
    public let value: String
    /// "since 11:43"
    public let below: String?
    /// The row stands among devices in other states, so that its own has to be seen.
    public let namesState: Bool
    public var id: String { source.id }

    /// `namesSite` when the title above the row does not have it.
    public init(_ source: ExploreRow, namesSite: Bool = true, namesState: Bool = false, _ context: RowContext) {
        let row = source.source
        let standing = DeviceStanding(row.text("availability_state"))
        let since = row.time("availability_changed_at")
        let length = since.map { lengthText(from: $0, to: context.now) }
        self.source = source
        self.standing = standing
        self.namesState = namesState
        name = deviceName(row) ?? noValue
        type = row.text("device_type")
        detail = devicePlace(row, namesSite: namesSite)
        if standing == .offline, !namesState {
            value = length ?? standing.rawValue
            below = since.map { "since \(context.point($0))" }
        } else {
            value = standing.rawValue
            below = length.map { "for \($0)" }
        }
    }
}

/// Devices of a list below one title.
public struct DeviceGroup: Identifiable, Sendable {
    /// "Offline at Porto". Nil when the control above the list says it all.
    public let title: String?
    public let rows: [DeviceRow]
    public var id: String { title ?? "" }

    /// The rows of a search or a filter, by their state. The server has put them in order.
    public static func byState(_ rows: [ExploreRow], _ context: RowContext) -> [Self] {
        let byStanding = Dictionary(grouping: rows) { DeviceStanding($0.source.text("availability_state")) }
        return DeviceStanding.allCases.compactMap { standing in
            byStanding[standing].map { rows in
                Self(title: standing.rawValue, rows: rows.map { DeviceRow($0, context) })
            }
        }
    }

    /// The rows of a segment as one list. `isWhole` when they are all of it. Without rows there is no group.
    public static func of(
        _ segment: DeviceSegment, _ rows: [ExploreRow], isWhole: Bool, at site: String?, _ context: RowContext
    ) -> [Self] {
        guard !rows.isEmpty else { return [] }
        let ordered = segment == .offline && isWhole ? firstToFailFirst(rows) : rows
        return [
            Self(
                title: site.map { "\(segment == .all ? "All devices" : segment.rawValue) at \($0)" },
                rows: ordered.map { DeviceRow($0, namesSite: site == nil, namesState: segment == .all, context) })
        ]
    }

    /// The server knows no order by the change.
    private static func firstToFailFirst(_ rows: [ExploreRow]) -> [ExploreRow] {
        let keys = rows.map { row in
            (row.source.time("availability_changed_at") ?? .distantFuture, deviceName(row.source) ?? "", row)
        }
        return keys.sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map(\.2)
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
