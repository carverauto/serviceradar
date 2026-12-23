import Foundation
import ServiceRadarCore

/// What the user may see and do. The email is theirs.
public struct StateAccess: Equatable, Sendable {
    public let hasDevices: Bool
    public let hasAlerts: Bool
    public let canChangeAlerts: Bool
    public let email: String?

    public init(hasDevices: Bool, hasAlerts: Bool, canChangeAlerts: Bool, email: String?) {
        self.hasDevices = hasDevices
        self.hasAlerts = hasAlerts
        self.canChangeAlerts = canChangeAlerts
        self.email = email
    }
}

/// The open alerts, the most severe first.
public struct OpenAlerts: Equatable, Sendable {
    public let at: Date
    public fileprivate(set) var alerts: [Alert]
    /// The server has more than these.
    public let hasMore: Bool
    /// Some of the further ones are critical too.
    public let hasMoreCritical: Bool
    /// The critical alerts are about more devices than one query asks for.
    let hasMoreDevices: Bool

    public init(at: Date, alerts: [Alert], hasMore: Bool) {
        self.at = at
        self.alerts = alerts
        self.hasMore = hasMore
        hasMoreCritical = hasMore && alerts.last.map { $0.level == .critical && $0.status != .acknowledged } ?? false
        let devices = Self.critical(alerts, at: at, isTaken: true).compactMap(\.deviceUID)
        hasMoreDevices = Set(devices).count > InstallationState.mostAlertDevices
    }

    /// Those that nobody has, or else the taken ones when `isTaken` wants them.
    fileprivate static func critical(_ alerts: [Alert], at now: Date, isTaken: Bool) -> [Alert] {
        let critical = alerts.filter { $0.level == .critical }
        let unowned = critical.filter { $0.waits(at: now) }
        return unowned.isEmpty && isTaken ? critical : unowned
    }
}

/// The devices that are offline.
///
/// Of the place that Home speaks about there are either the devices or, when they are too many, their number by type.
public struct Outage: Equatable, Sendable {
    /// In the order of the server, and without the devices that have no site.
    public var bySite: [Counted] = []
    public var devices: [DeviceState] = []
    public var byType: [Counted] = []
    /// How many devices a site has.
    public var sizes: [String: Int] = [:]

    public init() {}

    func offline(at site: String) -> Int { bySite.first { $0.name == site }?.count ?? 0 }
}

/// The second half of a round. What is nil is not asked for.
public struct OutageQueries: Equatable, Sendable {
    public var devices: PartQuery?
    public var types: PartQuery?
    public var sizes: PartQuery?
}

/// What Home shows.
public struct HomeRound: Equatable, Sendable {
    public let at: Date
    /// Nil when the user may not see devices, or when the server did not count them.
    public let devices: DeviceCounts?
    /// Of the last 24 hours, the newest first. Nil when the server did not give them.
    public fileprivate(set) var lastAlerts: [Alert]?
    public var outage = Outage()
    /// All devices by their type, while none is offline.
    public var byType: [Counted] = []

    public init(at: Date, devices: DeviceCounts?, lastAlerts: [Alert]?) {
        self.at = at
        self.devices = devices
        self.lastAlerts = lastAlerts
    }
}

/// What is known about the installation. Home, the tab Alerts, the badge and the red bar share it.
public struct InstallationState: Equatable, Sendable {
    /// More offline devices than this are counted by the server.
    public static let mostDevices = 24
    public static let mostSites = 5
    static let mostAlertDevices = 10
    /// After this time the state is not the one of now any more.
    static let old: TimeInterval = 600

    public var access: StateAccess
    public var home: HomeRound?
    public var open: OpenAlerts?
    /// Of the last seven days.
    public var resolvedCount: Int?
    /// The numbers of the server, for more alerts than the app has.
    public var levels: [Alert.Level: Int] = [:]
    /// Devices that critical alerts are about, by their ID.
    public var alertDevices: [String: DeviceState] = [:]
    /// Why the last round brought nothing.
    public var failure: APIError?

    public init(access: StateAccess) { self.access = access }

    /// The alerts are too old to be shown as the state of now.
    public func areAlertsOld(at now: Date) -> Bool { failure != nil || Self.isOld(open?.at, now) }
    public func isHomeOld(at now: Date) -> Bool { failure != nil || Self.isOld(home?.at, now) }

    /// When the server answered last. The state of Home can be older.
    var answeredAt: Date? { [open?.at, home?.at].compactMap(\.self).max() }

    private static func isOld(_ at: Date?, _ now: Date) -> Bool { at.map { now.timeIntervalSince($0) > old } ?? false }

    public var hasOpenCritical: Bool { open?.alerts.contains { $0.level == .critical } ?? false }

    /// The critical alerts that nobody has, the oldest first.
    public func unownedCritical(at now: Date) -> [Alert] {
        Self.oldestFirst(OpenAlerts.critical(open?.alerts ?? [], at: now, isTaken: false))
    }

    private static func oldestFirst(_ alerts: [Alert]) -> [Alert] {
        alerts.sorted { ($0.raisedAt ?? .distantFuture) < ($1.raisedAt ?? .distantFuture) }
    }

    /// The devices to ask for: those of the oldest alerts, in the order of the list. Of the alerts that nobody has, or
    /// else of the taken ones when `isTaken` wants them.
    public func uidsOfCriticalAlerts(at now: Date, isTaken: Bool) -> [String] {
        let critical = OpenAlerts.critical(open?.alerts ?? [], at: now, isTaken: isTaken)
        var oldest: Set<String> = []
        for case let uid? in Self.oldestFirst(critical).map(\.deviceUID) where oldest.count < Self.mostAlertDevices {
            oldest.insert(uid)
        }
        var known: Set<String> = []
        return critical.compactMap(\.deviceUID).filter { oldest.contains($0) && known.insert($0).inserted }
    }

    /// What to ask about an outage once its sites are known.
    public func outageQueries(_ round: HomeRound, at now: Date) -> OutageQueries {
        let scene = Scene(self, round, now: now)
        if scene.sites.count > 1 { return OutageQueries(sizes: .devicesBySite(scene.drawnSites)) }
        // Without the number of all devices only those of the alerts are known.
        if scene.speaksForItself || round.devices == nil && scene.sites.isEmpty { return OutageQueries() }
        let isLarge = scene.offline > Self.mostDevices
        return OutageQueries(
            devices: isLarge ? nil : .offlineDevices(at: scene.sites),
            types: isLarge ? .offlineByType(at: scene.sites) : nil,
            sizes: scene.sites.isEmpty ? nil : .devicesBySite(scene.sites))
    }

    /// Takes in what the server answered to a change of an alert.
    public mutating func apply(_ change: Alert) {
        func changed(_ alerts: [Alert]) -> [Alert] {
            alerts.map { $0.id == change.id ? Alert(change.merged(into: $0.row)) : $0 }
        }
        if change.status == .resolved, open?.alerts.contains(where: { $0.id == change.id }) == true {
            resolvedCount = resolvedCount.map { $0 + 1 }
        }
        if let alerts = home?.lastAlerts { home?.lastAlerts = changed(alerts) }
        if let alerts = open?.alerts { open?.alerts = changed(alerts).filter(\.isUnresolved) }
    }

    /// The text on the tab Alerts.
    public func badge(at now: Date) -> String? {
        guard let open, !areAlertsOld(at: now) else { return nil }
        let count = open.alerts.count { $0.waits(at: now) }
        return count == 0 ? nil : count > 99 ? "99+" : "\(count)\(open.hasMore ? "+" : "")"
    }

    /// What the red bar on the other tabs is about.
    public func redBar(_ context: RowContext) -> AlertBand? {
        guard !areAlertsOld(at: context.now), let alert = unownedCritical(at: context.now).first else { return nil }
        return band(alert, context)
    }

    func band(_ alert: Alert, _ context: RowContext) -> AlertBand {
        let device = alert.deviceUID.flatMap { alertDevices[$0] }
        return AlertBand(
            alert: alert, site: device?.site, length: alert.raisedAt.map { lengthText(from: $0, to: context.now) },
            offlineSince: device.flatMap { $0.isOffline ? $0.changedAt : nil })
    }
}

/// A critical alert that nobody has.
public struct AlertBand: Equatable, Identifiable, Sendable {
    public let alert: Alert
    let site: String?
    let length: String?
    /// When its device stopped answering.
    public let offlineSince: Date?

    public var id: String { alert.id ?? alert.title }

    /// "At Porto, for 17 min"
    public var detail: String {
        capitalized([site.map { "at \($0)" }, length.map { "for \($0)" }].compactMap(\.self).joined(separator: ", "))
    }

    /// "17 min, not acknowledged"
    public var shortDetail: String {
        capitalized([length, "not acknowledged"].compactMap(\.self).joined(separator: ", "))
    }
}
