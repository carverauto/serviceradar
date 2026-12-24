import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// What there is about a device, apart from what is known about itself.
public enum DeviceSection: CaseIterable, Sendable {
    case availability
    case alerts
    case usage
    case interfaces
    case cameras
    /// The logs, events and flows of the device open as lists.
    case links

    public static let linkedLists: [ExploreList] = [.logs, .events, .flows]

    public var title: String {
        switch self {
        case .availability: "Availability"
        case .alerts: "Open alerts"
        case .usage: "Agent metrics"
        case .interfaces: "Interfaces"
        case .cameras: "Cameras"
        case .links: "More"
        }
    }

    /// Those that the user may see.
    public static func visible(for access: ExploreAccess) -> [DeviceSection] {
        allCases.filter { section in
            switch section {
            case .availability, .interfaces: true
            case .alerts: access.canSee(.alerts)
            case .usage: access.canSee(.metrics)
            case .cameras: access.canSeeCameras
            case .links: linkedLists.contains(where: access.canSee)
            }
        }
    }
}

/// A device. Its sections load by themselves when the user gets to see them.
@MainActor @Observable
public final class DeviceScreen: ScreenModel {
    public let uid: String
    /// What to show until the device is here.
    public let title: String
    /// Fails as not found when there is no such device.
    public let identity: Part<SRQLRow>
    public let availability: Part<[SRQLRow]>
    public let alerts: Part<[SRQLRow]>
    public let interfaces: Part<[SRQLRow]>
    public let cameras: Part<[SRQLRow]>
    /// The time range of all charts.
    public private(set) var time = TimeRange.last24Hours

    private let usage: [UsageChart: Part<[SRQLRow]>]
    @ObservationIgnored private let source: ExploreSource

    init(_ uid: String, title: String, source: ExploreSource) {
        self.uid = uid
        self.title = title
        self.source = source
        identity = source.row(.device(uid))
        availability = source.part(.availability(of: uid))
        alerts = source.part(.openAlerts(of: uid))
        interfaces = source.part(.interfaces(of: uid))
        cameras = source.part(.cameras(of: uid))
        let time = TimeRange.last24Hours
        usage = Dictionary(
            uniqueKeysWithValues: UsageChart.allCases.map { ($0, source.part(.usage($0, of: uid, time))) })
    }

    public func usage(_ chart: UsageChart) -> Part<[SRQLRow]> { usage[chart]! }

    /// The agent sent nothing in the time range.
    public var hasNoUsage: Bool { usage.values.allSatisfy { $0.state == .empty } }

    public func setTime(_ range: TimeRange) {
        guard range != time else { return }
        time = range
        for (chart, part) in usage { part.restart(source.load(.usage(chart, of: uid, range))) }
    }

    /// Loads what changes often again as it gets old, until the calling task is cancelled.
    public func keepFresh() async {
        identity.show()
        await everySecond(source.time) {
            identity.refreshIfDue()
            availability.refreshIfDue()
            alerts.refreshIfDue()
        }
    }

    /// Loads every section again that the user has seen.
    public func refresh() async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.identity.refresh() }
            for part in sections {
                group.addTask { await part.refresh() }
            }
        }
    }

    func close() {
        identity.close()
        for part in sections { part.close() }
    }

    private var sections: [Part<[SRQLRow]>] { [availability, alerts, interfaces, cameras] + usage.values }

    /// The server has a newer state of an alert.
    func changed(_ change: Alert) {
        alerts.change { rows in rows.map { Alert($0).id == change.id ? change.merged(into: $0) : $0 } }
    }

    /// The query for everything a list has about the device.
    public func query(for list: ExploreList) -> String {
        var query = ExploreQuery(list, scope: .device(uid, row: identity.value, in: list))
        if list == .alerts {
            query.choose(nil, in: "Status")
            query.setTime(.last30Days)
        }
        return query.text
    }
}

/// All interfaces of a device.
@MainActor @Observable
public final class InterfacesScreen: ScreenModel {
    public let uid: String
    public let rows: RowList

    @ObservationIgnored private let source: ExploreSource
    @ObservationIgnored private var isOpen = false

    init(_ uid: String, source: ExploreSource) {
        self.uid = uid
        self.source = source
        rows = source.rowList()
    }

    /// As `ListScreen.keepFresh`.
    public func keepFresh() async {
        if !isOpen {
            isOpen = true
            let query = PartQuery.interfaces(of: uid)
            Task { await rows.open(query.text, pageSize: query.limit) }
        }
        await everySecond(source.time) { rows.refreshIfDue() }
    }

    func close() { rows.close() }
}

/// An interface of a device, and what goes through it.
@MainActor @Observable
public final class InterfaceScreen: ScreenModel {
    public let uid: String
    public let row: SRQLRow
    /// Nil when nothing counts its traffic.
    public let traffic: Part<[SRQLRow]>?
    public private(set) var time = TimeRange.last24Hours

    @ObservationIgnored private let source: ExploreSource
    private let index: Int64?

    init(_ uid: String, row: SRQLRow, source: ExploreSource) {
        self.uid = uid
        self.row = row
        self.source = source
        index = InterfaceView.index(row)
        traffic = index.map { source.part(.traffic(ofInterface: $0, of: uid, .last24Hours)) }
    }

    public func setTime(_ range: TimeRange) {
        guard range != time, let index else { return }
        time = range
        traffic?.restart(source.load(.traffic(ofInterface: index, of: uid, range)))
    }

    func close() { traffic?.close() }
}
