import Foundation
import Observation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing
import ServiceRadarExplore

/// A device. All parts of its page load when it opens, and those that need to know its state follow.
@MainActor @Observable
public final class DeviceScreen: ScreenModel {
    typealias Rows = Part<[SRQLRow]>

    /// The time around the failure of a device.
    struct Outage {
        let start: Date
        let replies: Rows?
        let logs: Rows?
    }

    /// What passes through the ports.
    struct PortLoad {
        let received, sent, errors: Rows
        var all: [Rows] { [received, sent, errors] }
    }

    /// What one request measures.
    enum MeasureSource: Hashable, CaseIterable { case replies, agent }

    struct MeasureKey: Hashable {
        let source: MeasureSource
        let range: TimeRange
    }

    /// From this time on nobody asks what happened around the failure.
    private static let oldOutage: TimeInterval = 7 * 86400

    public let uid: String
    /// What to show until the device is here.
    public let title: String
    /// Fails as not found when there is no such device.
    public let identity: Part<SRQLRow>
    let changes: Rows
    let alerts: Rows
    let ports: Rows
    let cameras: Rows
    private(set) var outage: Outage?
    /// The devices at the site of a device that is offline, by their state.
    private(set) var siteCounts: Rows?
    private(set) var load: PortLoad?
    private(set) var measured: [MeasureKey: Rows] = [:]

    /// Of the charts.
    public private(set) var range = TimeRange.last24Hours
    private(set) var chosenMeasure: DeviceMeasure?
    /// Where the finger is or was. Nil for the last measurement.
    public private(set) var moment: Date?

    @ObservationIgnored let source: ExploreSource
    @ObservationIgnored private var access: ExploreAccess?

    init(_ uid: String, title: String, source: ExploreSource) {
        self.uid = uid
        self.title = title
        self.source = source
        identity = source.row(.device(uid))
        changes = source.part(.changes(of: uid))
        alerts = source.part(.openAlerts(ofAny: [uid]))
        ports = source.part(.ports(of: uid))
        cameras = source.part(.cameras(of: uid))
    }

    // MARK: Measures

    /// Those that have a measurement in the last 24 hours.
    public var measures: [DeviceMeasure] {
        DeviceMeasure.all.filter { measure in
            samples(of: measure, .last24Hours)?.contains { $0.value != nil } == true
        }
    }

    public var measure: DeviceMeasure? {
        let measures = measures
        return [chosenMeasure, measureOfAlert].compactMap(\.self).first(where: measures.contains) ?? measures.first
    }

    /// What the alert of the answer bar is about.
    private var measureOfAlert: DeviceMeasure? { answeredAlert.flatMap(DeviceMeasure.init) }

    var answeredAlert: Alert? {
        alerts.value.flatMap { Self.answered($0.map(Alert.init).filter(\.isUnresolved)) }
    }

    public func choose(_ measure: DeviceMeasure) {
        chosenMeasure = measure
        ask(measure.source, range)?.show()
    }

    public func choose(_ range: TimeRange) {
        self.range = range
        moment = nil
        if let measure { ask(measure.source, range)?.show() }
    }

    /// Nil for the last measurement.
    public func choose(moment: Date?) { self.moment = moment }

    /// Nil before the answer.
    func samples(of measure: DeviceMeasure, _ range: TimeRange) -> [Sample]? {
        guard let part = measured[MeasureKey(source: measure.source, range: range)] else { return nil }
        return part.state == .empty ? [] : part.value.map(measure.samples)
    }

    /// Nil without the permission for it.
    private func ask(_ source: MeasureSource, _ range: TimeRange) -> Rows? {
        guard access?.canSee(.metrics) == true else { return nil }
        let key = MeasureKey(source: source, range: range)
        if let part = measured[key] { return part }
        let part = self.source.part(source == .replies ? .replies(of: uid, range) : .usage(of: uid, range))
        measured[key] = part
        return part
    }

    // MARK: Asking

    /// Loads all of the page, and loads it again as it gets old, until the calling task is cancelled. For use while the
    /// screen is visible.
    public func keepFresh(_ access: ExploreAccess) async {
        self.access = access
        for source in MeasureSource.allCases { _ = ask(source, .last24Hours) }
        for part in own { part.show() }
        identity.show()
        Task {
            _ = await identity.loaded()
            askAroundOutage()
            _ = await ports.loaded()
            askForLoad()
        }
        await everySecond(source.time) {
            identity.refreshIfDue()
            // The other ranges stay as they are until the user comes back to them.
            for part in own + following where part.isAsked && !isOldOutage(part) { part.refreshIfDue() }
            askAroundOutage()
            askForLoad()
        }
    }

    /// Those that need nothing but the ID of the device.
    private var own: [Rows] {
        var parts = [changes, ports, cameras]
        if access?.canSee(.alerts) == true { parts.append(alerts) }
        parts += MeasureSource.allCases.compactMap { measured[MeasureKey(source: $0, range: .last24Hours)] }
        if let measure, range != .last24Hours, let part = ask(measure.source, range) { parts.append(part) }
        return parts
    }

    private var following: [Rows] {
        ([siteCounts, outage?.replies, outage?.logs].compactMap(\.self)) + (load?.all ?? [])
    }

    var state: DeviceState? { identity.value.flatMap(DeviceState.init) }
    /// Where the device is.
    public var site: String? { state?.site }
    private var isOffline: Bool { state?.isOffline == true }

    /// Half an hour after the failure nothing new comes.
    private func isOldOutage(_ part: Rows) -> Bool {
        guard let outage, part === outage.replies || part === outage.logs, part.state != .loading else { return false }
        return source.now().timeIntervalSince(outage.start) > 1920
    }

    private func askAroundOutage() {
        guard let access, let device = state, device.isOffline else {
            (outage, siteCounts) = (nil, nil)
            return
        }
        if siteCounts == nil, let name = device.site {
            siteCounts = source.part(.devicesByAvailability(at: name))
            siteCounts?.show()
        }
        guard let start = device.changedAt,
            source.now().timeIntervalSince(start) <= Self.oldOutage
        else {
            outage = nil
            return
        }
        guard outage?.start != start else { return }
        let uid = uid
        let next = Outage(
            start: start,
            replies: access.canSee(.metrics)
                ? source.part { .replyTimes(of: uid, in: AlertTime(stopped: start, now: $0)) } : nil,
            logs: access.canSee(.logs)
                ? source.part { .lastLogs(of: uid, in: AlertTime(stopped: start, now: $0)) } : nil)
        outage = next
        next.replies?.show()
        next.logs?.show()
    }

    /// The answers about the ports of a device that answers are not here yet.
    var isLoadingLoad: Bool {
        guard access?.canSee(.metrics) == true, ports.value != nil else { return false }
        return load?.all.contains { $0.state == .loading } ?? true
    }

    private func askForLoad() {
        guard identity.value != nil, !isOffline, ports.value != nil, access?.canSee(.metrics) == true else {
            if isOffline { load = nil }
            return
        }
        guard load == nil else { return }
        let next = PortLoad(
            received: source.part(.received(byPortsOf: uid)), sent: source.part(.sent(byPortsOf: uid)),
            errors: source.part(.errors(ofPortsOf: uid)))
        load = next
        for part in next.all { part.show() }
    }

    /// Loads all of it again.
    public func refresh() async {
        let parts = own + following
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.identity.refresh() }
            for part in parts { group.addTask { await part.refresh() } }
        }
    }

    /// Something is on its way for the first time.
    public var isLoading: Bool {
        identity.state == .loading || (own + following).contains { $0.isAsked && $0.state == .loading }
    }

    /// The server has a newer state of an alert.
    func changed(_ change: Alert) {
        alerts.change { rows in rows.map { Alert($0).id == change.id ? change.merged(into: $0) : $0 } }
    }

    // MARK: Lists

    /// Those that the page of the device leads to.
    var links: [ExploreList] {
        [.logs, .events, .flows, .alerts].filter { access?.canSee($0) == true }
    }

    /// The query for the lines around the failure of the device. Nil when it did not fail lately.
    public var logsOfOutage: String? {
        outage.map { PartQuery.logsList(ofAny: [uid], in: AlertTime(stopped: $0.start, now: source.now())) }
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

extension DeviceMeasure {
    var source: DeviceScreen.MeasureSource { self == .reply ? .replies : .agent }
}
