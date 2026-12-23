import Foundation

/// How many devices one check found offline.
public struct FailureStep: Equatable, Sendable {
    public let at: Date
    public let count: Int

    public init(at: Date, count: Int) {
        self.at = at
        self.count = count
    }
}

/// A device, or several of one type, that stopped answering.
public struct FailedGroup: Equatable, Sendable {
    /// "core-sw-01" or "5 access points". For a type that is drawn as a band only "Access points".
    public let name: String
    public let steps: [FailureStep]

    public init(name: String, steps: [FailureStep]) {
        self.name = name
        self.steps = steps.filter { $0.count > 0 }.sorted { $0.at < $1.at }
    }

    var count: Int { steps.reduce(0) { $0 + $1.count } }
}

/// A site where devices stopped answering.
public struct FailedSite: Equatable, Sendable {
    public let name: String
    public let devices: Int
    public let offline: Int
    /// The check that found the first of them.
    public let at: Date

    public init(name: String, devices: Int, offline: Int, at: Date) {
        self.name = name
        self.devices = devices
        self.offline = offline
        self.at = at
    }
}

/// The order in which devices failed. A line is thin while a device answers and a block since the check that missed
/// it. Devices that failed in the same check start at the same place.
public struct FailureOrder: Equatable, Sendable {
    /// A block that runs from its start to now.
    public struct Bar: Equatable, Sendable {
        public let start: Double
        public let top: Double
        public let height: Double
    }

    public struct Row: Equatable, Sendable {
        public let name: String
        /// Beside a band.
        public let count: Int?
        /// All of it failed in the first check.
        public let isFirst: Bool
        public let top: Double
        public let height: Double
        public let bars: [Bar]
    }

    /// More devices than this are bands, whose height is their number.
    public static let mostLines = 24

    public let rows: [Row]
    public let height: Double
    public let first: Date
    /// Where the first check is that missed a device.
    public let firstPlace: Double
    public let isBands: Bool

    /// Nil without a failure. `line` is the height of a line of text.
    public init?(_ groups: [FailedGroup], now: Date, line: Double = 20) {
        let groups = groups.filter { !$0.steps.isEmpty }
        guard let first = groups.compactMap(\.steps.first?.at).min() else { return nil }
        let window = TimeWindow(outageFrom: first, now: now)
        isBands = groups.reduce(0) { $0 + $1.count } > Self.mostLines
        let largest = Double(groups.map(\.count).max() ?? 1)
        var rows: [Row] = []
        var top = 0.0
        for group in groups {
            let isFirst = group.steps.allSatisfy { $0.at == first }
            let drawn = isBands ? max(3, 112 * Double(group.count) / largest) : Self.pitch * Double(group.count)
            let height = max(drawn, line)
            let blockTop = top + (height - drawn) / 2
            let bars =
                isBands
                ? Self.band(group, window, bottom: blockTop + drawn, height: drawn)
                : Self.lines(group, window, top: blockTop, isFirst: isFirst)
            rows.append(
                Row(
                    name: group.name, count: isBands ? group.count : nil, isFirst: isFirst, top: top, height: height,
                    bars: bars))
            top += height + (isBands ? 10 : 9)
        }
        self.rows = rows
        self.height = (rows.last?.top ?? 0) + (rows.last?.height ?? 0)
        self.first = first
        firstPlace = window.place(first)
    }

    private static let pitch = 8.6

    /// One line for each device. Those of the first check fill their whole height.
    private static func lines(_ group: FailedGroup, _ window: TimeWindow, top: Double, isFirst: Bool) -> [Bar] {
        group.steps.flatMap { Array(repeating: window.place($0.at), count: $0.count) }.enumerated().map {
            Bar(start: $1, top: top + Double($0) * pitch, height: isFirst ? pitch : pitch - 2.4)
        }
    }

    /// Blocks on top of each other. Each one reaches down to the bottom, so that no seam is seen.
    private static func band(_ group: FailedGroup, _ window: TimeWindow, bottom: Double, height: Double) -> [Bar] {
        var failed = 0
        return group.steps.map { step in
            failed += step.count
            let part = height * Double(failed) / Double(group.count)
            return Bar(start: window.place(step.at), top: bottom - part, height: part)
        }
    }

    /// What the picture proves, in one or two sentences.
    public func sentence(time: (Date) -> String) -> String {
        func names(_ rows: [Row]) -> String {
            listText(rows.map { row in row.count.map { "\(row.name) (\($0))" } ?? row.name })
        }
        let (early, late) = (rows.filter(\.isFirst), rows.filter { !$0.isFirst })
        if late.isEmpty { return "Offline since \(time(first)): \(names(early))." }
        if early.isEmpty { return "Offline, the first at \(time(first)): \(names(late))." }
        return "First at \(time(first)): \(names(early)). Then \(names(late))."
    }
}

/// The same for several sites. The block of a site is as high as its devices, and its solid part as those offline.
public struct SiteOrder: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
        public let site: FailedSite
        public let start: Double
        public let top: Double
        public let height: Double
        public let blockTop: Double
        public let blockHeight: Double
        public let offlineHeight: Double
    }

    public let rows: [Row]
    public let height: Double

    /// Nil without a site. `line` is the height of the two lines of text of a site.
    public init?(_ sites: [FailedSite], now: Date, line: Double = 38) {
        let sites = sites.filter { $0.offline > 0 && $0.devices >= $0.offline }.sorted { $0.at < $1.at }
        guard let first = sites.first, let largest = sites.map(\.devices).max() else { return nil }
        let window = TimeWindow(outageFrom: first.at, now: now)
        var rows: [Row] = []
        var top = 0.0
        for site in sites {
            let block = max(3, 46 * Double(site.devices) / Double(largest))
            let height = max(line, block)
            rows.append(
                Row(
                    site: site, start: window.place(site.at), top: top, height: height,
                    blockTop: top + (height - block) / 2, blockHeight: block,
                    offlineHeight: max(3, block * Double(site.offline) / Double(site.devices))))
            top += height + 12
        }
        self.rows = rows
        height = top - 12
    }

    public func sentence(time: (Date) -> String) -> String {
        rows.map { row in
            "\(row.site.name): \(row.site.offline) of \(row.site.devices) devices offline since \(time(row.site.at))."
        }.joined(separator: " ")
    }
}
