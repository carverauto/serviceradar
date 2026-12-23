import Foundation

/// One outage of a site.
public struct Outage: Equatable, Sendable {
    public let from: Date
    /// Nil while it lasts.
    public let to: Date?
    public let devices: Int

    public init(from: Date, to: Date?, devices: Int) {
        self.from = from
        self.to = to
        self.devices = devices
    }

    func length(until now: Date) -> TimeInterval { (to ?? now).timeIntervalSince(from) }
}

/// The outages of one site, or of everything when it has no name.
public struct SiteOutages: Equatable, Sendable {
    public let name: String
    public let outages: [Outage]

    public init(name: String, outages: [Outage]) {
        self.name = name
        self.outages = outages
    }
}

/// The outages of 24 hours, one line for each site. The length of a block is the time, its depth the number of devices.
public struct DayLanes: Equatable, Sendable {
    public struct Block: Equatable, Sendable {
        public let start: Double
        public let end: Double
        public let depth: Double
    }

    public struct Row: Equatable, Sendable {
        public let name: String
        public let blocks: [Block]
        /// The largest block of the line, and what is written beside it.
        public let named: Block?
        public let label: String
        let sentence: String
    }

    public let rows: [Row]
    /// Sites without an outage. They share the last line.
    public let otherSites: Int
    public let window: TimeWindow

    public init(_ sites: [SiteOutages], otherSites: Int, now: Date) {
        let window = TimeWindow(start: now - 86400, now: now)
        rows = sites.map { site in Self.row(site, window) }
        self.otherSites = otherSites
        self.window = window
    }

    public var otherSitesText: String { otherSites == 1 ? "1 other site" : "\(otherSites) other sites" }

    private static func row(_ site: SiteOutages, _ window: TimeWindow) -> Row {
        let outages = site.outages.filter { ($0.to ?? window.now) > window.start && $0.from <= window.now }
        func block(_ outage: Outage) -> Block {
            Block(
                start: window.place(outage.from), end: window.place(outage.to ?? window.now),
                depth: 4 + min(17, 1.4 * Double(outage.devices)))
        }
        let largest = outages.max {
            ($0.devices, $0.length(until: window.now)) < ($1.devices, $1.length(until: window.now))
        }
        guard let largest else {
            return Row(name: site.name, blocks: [], named: nil, label: "", sentence: "none")
        }
        let length = durationText(largest.length(until: window.now))
        let one = "\(devicesText(largest.devices)) for \(length)\(largest.to == nil ? " until now" : "")"
        return Row(
            name: site.name, blocks: outages.map(block), named: block(largest),
            label: largest.devices > 1 ? "\(devicesText(largest.devices)), \(length)" : length,
            sentence: outages.count == 1 ? one : "\(outages.count) outages, the largest \(one)")
    }

    public var sentence: String {
        if rows.allSatisfy(\.blocks.isEmpty) { return "No outage in the last 24 hours." }
        var parts = rows.map { $0.name.isEmpty ? "\($0.sentence)." : "\($0.name): \($0.sentence)." }
        if otherSites > 0 { parts.append("None at \(otherSitesText).") }
        return "Outages in the last 24 hours. " + parts.joined(separator: " ")
    }
}
