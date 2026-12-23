import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarExplore

/// All ports of a device, with the same answers as its page.
@MainActor @Observable
public final class PortsScreen: ScreenModel {
    public let device: DeviceScreen
    /// Page by page, for a device with more ports than its page asks for.
    public let rest: RowList

    @ObservationIgnored private var isOpen = false

    init(_ device: DeviceScreen) {
        self.device = device
        rest = device.source.rowList()
    }

    /// As `DeviceScreen.keepFresh`.
    public func keepFresh(_ access: ExploreAccess) async { await device.keepFresh(access) }

    /// The app sees that the first answer has not all ports.
    public func openRest() {
        guard !isOpen else { return }
        isOpen = true
        let query = PartQuery.allPorts(of: device.uid)
        Task { await rest.open(query.text, pageSize: query.limit) }
    }

    public func title(_ context: RowContext) -> String {
        "Ports of \(device.identity.value.map { DeviceView($0, uid: device.uid, context).name } ?? device.title)"
    }

    public func restContents(installation name: String, _ context: RowContext) -> ListContents {
        ListContents(
            [rest], RowPages.interfaces.rows(rest.results.pages, context), empty: "No ports are known.",
            refreshes: false, name: name, context)
    }
}

/// A port of a device, and what goes through it.
@MainActor @Observable
public final class InterfaceScreen: ScreenModel {
    public let uid: String
    public let row: SRQLRow
    /// The row is from before the device went offline.
    public let isOffline: Bool
    /// Nil when nothing counts its traffic.
    public let traffic: Part<[SRQLRow]>?
    public private(set) var range = TimeRange.last24Hours
    public private(set) var direction = Traffic.received
    /// Where the finger is or was. Nil for the last measurement.
    public private(set) var moment: Date?

    @ObservationIgnored private let source: ExploreSource
    private let index: Int64?

    init(_ uid: String, row: SRQLRow, isOffline: Bool, source: ExploreSource) {
        self.uid = uid
        self.row = row
        self.isOffline = isOffline
        self.source = source
        index = InterfaceView.index(row)
        traffic = index.map { source.part(.traffic(ofInterface: $0, of: uid, .last24Hours)) }
    }

    public func choose(_ direction: Traffic) { self.direction = direction }

    /// Nil for the last measurement.
    public func choose(moment: Date?) { self.moment = moment }

    public func choose(_ range: TimeRange) {
        guard range != self.range, let index else { return }
        self.range = range
        moment = nil
        traffic?.restart(source.load(.traffic(ofInterface: index, of: uid, range)))
    }
}
