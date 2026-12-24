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
    public private(set) var choice: PortChoice

    @ObservationIgnored private var asksForRest = false

    init(_ device: DeviceScreen, _ choice: PortChoice) {
        self.device = device
        self.choice = choice
        rest = device.source.rowList()
    }

    private var query: PartQuery { .ports(of: device.uid, choice) }

    /// As `DeviceScreen.keepFresh`.
    public func keepFresh(_ access: ExploreAccess) async {
        if !asksForRest, DevicePorts.mayLack(device.ports.value ?? []) {
            asksForRest = true
            askForRest()
        }
        await device.keepFresh(access)
    }

    public func choose(_ choice: PortChoice) {
        guard choice != self.choice else { return }
        self.choice = choice
        if asksForRest { askForRest() }
    }

    private func askForRest() {
        let query = query
        Task { await rest.open(query.text, pageSize: query.limit) }
    }

    public func refresh() async {
        await device.refresh()
        if asksForRest { await rest.refresh() }
    }

    /// Asks again for the page that failed. Those that are here stay.
    public func retry() { Task { await rest.retry() } }

    /// The first page of the rows is on its way.
    public var isWaitingForRest: Bool {
        asksForRest && (rest.text != query.text || rest.results.phase == .loadingFirst)
    }

    public func title(_ context: RowContext) -> String {
        "Ports of \(device.identity.value.map { DeviceView($0, uid: device.uid, context).name } ?? device.title)"
    }

    /// What the numbers of the choices do not say: "2 ports are down, 2 have errors. Load now".
    public func caption(_ context: RowContext) -> String? {
        guard let ports = device.ports(context).value else { return nil }
        let parts = [ports.isCut ? ports.title : ports.faults, ports.state].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }

    /// Until the first page is here, the ports that the page of the device knows.
    public func ports(_ context: RowContext) -> DeviceSection<DevicePorts> {
        let known = device.ports(context)
        guard case .shown(let ports) = known, ports.isCut, rest.text == query.text, !rest.results.pages.isEmpty else {
            return known
        }
        return .shown(ports.with(rest.results.pages.flatMap(\.rows)))
    }

    /// What there is to say about the pages.
    public func restContents(installation name: String, empty: String, _ context: RowContext) -> ListContents {
        ListContents(
            [rest], RowPages.interfaces.rows(rest.results.pages, context), empty: empty, refreshes: false, name: name,
            context)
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
