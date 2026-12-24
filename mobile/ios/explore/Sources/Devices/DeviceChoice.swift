import ServiceRadarDashboards

/// One of the lists of the tab Devices, in the order of the control.
public enum DeviceSegment: String, CaseIterable, Sendable {
    case online = "Online"
    case offline = "Offline"
    case all = "All"

    /// "Offline 12", or the word alone when the number is not known.
    public func title(_ count: Int?, _ formats: Formats) -> String {
        count.map { "\(rawValue) \(formats.count($0))" } ?? rawValue
    }

    /// What to say when the list has no devices. Nil when there are none at all.
    public func emptyText(at site: String?) -> String? {
        let place = site.map { " at \($0)" } ?? ""
        return switch self {
        case .online: "No device is online\(place)."
        case .offline: "No device is offline\(place)."
        case .all: site == nil ? nil : "No devices\(place)."
        }
    }

    func count(in counts: DeviceCounts) -> Int {
        switch self {
        case .online: counts.online
        case .offline: counts.offline
        case .all: counts.all
        }
    }
}

/// What the user wants to see on the tab Devices.
public struct DeviceChoice: Equatable, Sendable {
    /// Nil for all sites.
    public var site: String?
    /// Nil until the devices are counted or the user chooses one.
    public var segment: DeviceSegment?

    public init(site: String? = nil, segment: DeviceSegment? = nil) {
        self.site = site
        self.segment = segment
    }

    /// The segment that is shown. Without a choice it is the first one that is not known to be empty. `tally` is nil
    /// when the devices could not be counted.
    public func shown(_ tally: DeviceTally?) -> DeviceSegment {
        segment ?? DeviceSegment.allCases.first { tally?.count($0, at: site) != 0 } ?? .all
    }

    /// The choice when `new` counts take the place of the `old` ones. The segment that the first counts open stays as
    /// one that the user chose, until it becomes empty. One that was empty when the user chose it stays, too. A site
    /// that is gone is no choice, and without any device nothing is.
    public func after(_ old: DeviceTally?, _ new: DeviceTally?) -> Self {
        guard let new else { return Self(segment: segment) }
        if new.counts.all == 0 { return Self() }
        let place = new.sites.contains { $0.site == site } ? site : nil
        let hasEmptied = segment.map { (old?.count($0, at: site) ?? 0) > 0 && new.count($0, at: place) == 0 } ?? false
        let kept = Self(site: place, segment: hasEmptied ? nil : segment)
        return Self(site: place, segment: kept.shown(new))
    }
}
