import Foundation

/// What the sentence of Home is about: the critical alerts that nobody has, or else those that somebody has. Without
/// any, all offline devices count.
struct Scene {
    private static let day: TimeInterval = 86400

    let outage: Outage
    let alerts: [Alert]
    /// Somebody has all critical alerts.
    let isOwned: Bool
    /// The app does not have all critical alerts, or not all of their devices. The sentence is about everything that
    /// is offline then.
    let isCut: Bool
    /// An alert that is about no offline device speaks for itself.
    let speaksForItself: Bool
    /// The offline devices of the alerts.
    let alertDevices: [DeviceState]
    /// The sites of the alerts, in the order of the server. Empty when the devices have no site.
    let sites: [String]
    /// What the sentence names. Empty when a place would hold for some of the devices only.
    let places: [String]
    /// How many devices the sentence is about.
    let offline: Int
    /// Of the place, as far as they are known.
    let recent: [DeviceState]
    /// Offline for days, and so not part of what happened now.
    let longer: [DeviceState]

    init(_ state: InstallationState, _ round: HomeRound, now: Date) {
        outage = round.outage
        let critical = (state.open?.alerts ?? []).filter { $0.level == .critical }
        let unowned = state.unownedCritical(at: now)
        let isListCut = state.open?.hasMoreCritical == true
        isOwned = unowned.isEmpty && !isListCut
        alerts = unowned.isEmpty ? critical : unowned
        isCut = isListCut || !critical.isEmpty && state.open?.hasMoreDevices == true
        var known: Set<String> = []
        let alertDevices = alerts.compactMap { $0.deviceUID.flatMap { state.alertDevices[$0] } }
            .filter { $0.isOffline && known.insert($0.uid).inserted }
        self.alertDevices = alertDevices
        speaksForItself = !alerts.isEmpty && (alertDevices.isEmpty || isCut && round.devices == nil)

        let bySite = outage.bySite
        let isAllNamed = bySite.reduce(0) { $0 + $1.count } == round.devices?.offline
        let found = Set(alertDevices.compactMap(\.site))
        let named = bySite.compactMap(\.name)
        let sites = isCut ? isAllNamed ? named : [] : named.filter(found.contains)
        let all =
            sites.isEmpty || isCut
            ? round.devices?.offline ?? alertDevices.count
            : bySite.reduce(0) { $0 + ($1.name.map(sites.contains) == true ? $1.count : 0) }

        let devices = outage.devices.isEmpty ? alertDevices : outage.devices
        func isLong(_ device: DeviceState) -> Bool {
            device.changedAt.map { now.timeIntervalSince($0) >= Self.day } ?? false
        }
        let new = devices.filter { !isLong($0) }
        // Not without all of them: then nobody knows how many stopped now.
        let isDivided =
            outage.devices.count == all && !new.isEmpty && new.count < devices.count
            && !alertDevices.contains(where: isLong)
        recent = isDivided ? new : devices
        longer = isDivided ? devices.filter(isLong) : []
        offline = isDivided ? new.count : all
        self.sites = sites
        let newSites = Set(new.compactMap(\.site))
        places =
            !sites.isEmpty
            ? sites : !isDivided ? isAllNamed ? named : [] : new.allSatisfy { $0.site != nil } ? newSites.sorted() : []
    }

    /// Those that stopped first, in the order of the server. There is room for no more of them.
    var drawnSites: [String] {
        let starts = sites.enumerated().map { (since(at: $1) ?? .distantFuture, $0) }.sorted { $0 < $1 }
        let drawn = Set(starts.prefix(InstallationState.mostSites).map { sites[$0.1] })
        return sites.filter(drawn.contains)
    }

    var since: Date? { recent.compactMap(\.changedAt).min() }

    /// Those that stopped in the first minute, by name.
    var first: [DeviceState] {
        guard let since else { return [] }
        return recent.filter { $0.changedAt.map { minute(of: $0) == minute(of: since) } ?? false }
            .sorted { $0.name < $1.name }
    }

    /// When the devices of an alert at the site stopped.
    func since(at site: String) -> Date? {
        // An older one may be missing.
        isCut ? nil : alertDevices.filter { $0.site == site }.compactMap(\.changedAt).min()
    }
}

func minute(of at: Date) -> Int { Int((at.timeIntervalSince1970 / 60).rounded(.down)) }
