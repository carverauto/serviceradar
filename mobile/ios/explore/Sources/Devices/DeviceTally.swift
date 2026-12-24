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

/// The devices of a site.
public struct SiteCount: Equatable, Identifiable, Sendable {
    /// Nil for the devices without a site. No query finds them.
    public let site: String?
    public let counts: DeviceCounts
    /// The server may have more devices there than it counted.
    public let isCut: Bool

    public var id: String { site ?? "" }
    public var name: String { site ?? "Without a site" }
    /// A device that nobody knows about is no trouble yet.
    public var hasTrouble: Bool { counts.offline > 0 }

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

    /// From the answer to `devicesBySiteAndState`. Nil when its rows have no counts in them. Without rows there is no
    /// device. `all` are the counts of all devices when some groups may be missing.
    public init?(_ rows: [SRQLRow], all: DeviceCounts? = nil) {
        let groups = rows.map(\.counted).filter { $0.integer("devices") != nil }
        guard !groups.isEmpty || rows.isEmpty else { return nil }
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
                let order = [(second.offline, first.offline), (second.all, first.all)]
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
        let isOnline = others.allSatisfy { $0.counts.online == $0.counts.all }
        return others.count > 1 && isOnline ? "\(text), all online" : text
    }

    /// Nil when the server may have more of them than it counted.
    public func count(_ segment: DeviceSegment, at site: String?) -> Int? {
        guard let site else { return segment.count(in: counts) }
        guard let found = sites.first(where: { $0.site == site }) else { return 0 }
        let count = segment.count(in: found.counts)
        return found.isCut && (segment == .all || count == 0) ? nil : count
    }
}
