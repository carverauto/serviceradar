import ServiceRadarDashboards

/// Whether a device answers. One that was never checked is unknown.
public enum DeviceStanding: String, CaseIterable, Sendable {
    case offline = "Offline"
    case unknown = "Unknown"
    case online = "Online"

    /// From the code of the server.
    init(_ code: String?) {
        self =
            switch code {
            case "available": .online
            case "unavailable": .offline
            default: .unknown
            }
    }
}

/// What the list of the tab Devices has.
public enum DeviceSegment: String, CaseIterable, Sendable {
    case offline = "Offline"
    case unknown = "Unknown"
    case all = "All"
}

/// The devices of a site.
public struct SiteCount: Equatable, Identifiable, Sendable {
    /// Nil for the devices without a site. No query finds them.
    public let site: String?
    public let counts: DeviceCounts
    /// The server may have more devices there than it counted.
    public let isCut: Bool

    public var id: String { site ?? "" }
    public var name: String { site ?? "Without a site" }
    public var hasTrouble: Bool { counts.offline + counts.unknown > 0 }

    /// "12 of 31 offline", "2 of 27 unknown" or "34".
    public func text(_ formats: Formats) -> String {
        func part(_ count: Int) -> String {
            isCut ? formats.count(count) : "\(formats.count(count)) of \(formats.count(counts.all))"
        }
        if counts.offline > 0 { return "\(part(counts.offline)) offline" }
        return counts.unknown > 0 ? "\(part(counts.unknown)) unknown" : formats.count(counts.all)
    }
}

/// How many devices the server counted at each site and in each state.
public struct DeviceTally: Equatable, Sendable {
    static let mostSites = 12

    /// Of all sites.
    public let counts: DeviceCounts
    /// Those with trouble first. Empty when no device has a site.
    public let sites: [SiteCount]

    /// From the answer to `devicesBySiteAndState`. Nil when it has no counts in it. `all` are those of all devices when
    /// some groups may be missing.
    public init?(_ rows: [SRQLRow], all: DeviceCounts? = nil) {
        let groups = rows.map(\.counted).filter { $0.integer("devices") != nil }
        guard !groups.isEmpty else { return nil }
        let bySite = Dictionary(grouping: groups) { row in row.text("tags.site").flatMap { $0 == "Unknown" ? nil : $0 }
        }
        let sites = bySite.map { SiteCount(site: $0, counts: DeviceCounts($1), isCut: all != nil) }
        counts = all ?? DeviceCounts(groups)
        self.sites =
            sites.allSatisfy { $0.site == nil }
            ? []
            : sites.sorted { left, right in
                guard left.site != nil, right.site != nil else { return left.site != nil }
                let (first, second) = (left.counts, right.counts)
                let order = [
                    (second.offline, first.offline), (second.unknown, first.unknown), (second.all, first.all),
                ]
                return order.first { $0 != $1 }.map { $0 < $1 } ?? (left.name < right.name)
            }
    }

    /// Whether `rows` may lack groups, so that the devices have to be counted on their own.
    public static func isCut(_ rows: [SRQLRow]) -> Bool { rows.count >= PartQuery.mostSiteGroups }

    /// The sites that have a place on the tab.
    public var firstSites: [SiteCount] { Array(sites.prefix(Self.mostSites)) }

    /// "128 more sites, all online"
    public func moreSites(_ formats: Formats) -> String? {
        let others = sites.dropFirst(Self.mostSites)
        if others.isEmpty { return nil }
        let text = "\(formats.count(others.count)) more \(others.count == 1 ? "site" : "sites")"
        return others.count == 1 || others.contains(where: \.hasTrouble) ? text : "\(text), all online"
    }

    /// The site of all devices that are offline.
    var onlySiteOffline: String? {
        let sites = sites.filter { $0.counts.offline > 0 }
        return sites.count == 1 ? sites[0].site : nil
    }

    /// What the user can choose from. Empty without a choice.
    public func segments(at site: String?) -> [DeviceSegment] {
        let counts = counts(at: site)
        let segments = DeviceSegment.allCases.filter { count($0, counts) > 0 }
        return segments.count > 1 ? segments : []
    }

    /// "Offline 12". The number of all devices of a site is missing when the server may have more.
    public func title(of segment: DeviceSegment, at site: String?, _ formats: Formats) -> String {
        if segment == .all, let site = sites.first(where: { $0.site == site }), site.site != nil, site.isCut {
            return segment.rawValue
        }
        return "\(segment.rawValue) \(formats.count(count(segment, counts(at: site))))"
    }

    /// The one that is shown. A segment that has become empty is not.
    public func segment(_ chosen: DeviceSegment?, at site: String?) -> DeviceSegment {
        let segments = segments(at: site)
        return chosen.flatMap { segments.contains($0) ? $0 : nil } ?? (counts(at: site).offline > 0 ? .offline : .all)
    }

    private func counts(at site: String?) -> DeviceCounts {
        guard let site else { return counts }
        return sites.first { $0.site == site }?.counts ?? DeviceCounts([])
    }

    private func count(_ segment: DeviceSegment, _ counts: DeviceCounts) -> Int {
        switch segment {
        case .offline: counts.offline
        case .unknown: counts.unknown
        case .all: counts.all
        }
    }
}
