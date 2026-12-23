import Foundation
import ServiceRadarDrawing

/// A line in the order of failure: a device, several devices of a type, or a site.
public struct FailureLine: Equatable, Identifiable, Sendable {
    public let name: String
    public let count: Int
    /// How many there are, when it is known.
    public var whole: Int?
    /// Empty when the server only counted the devices.
    public var steps: [FailureStep] = []
    public var isFirst = false

    public var id: String { name }

    /// When its devices stopped, each time once.
    public func starts(_ context: RowContext) -> [String] {
        steps.map(\.at).sorted().map(context.point).reduce(into: []) { if $0.last != $1 { $0.append($1) } }
    }
}

/// The outage as Home draws it.
public enum HomeOutage: Equatable, Sendable {
    case devices([FailureLine])
    /// More devices than there is room for, so that the server counted them.
    case types([FailureLine])
    case sites([FailureLine])

    public var lines: [FailureLine] {
        switch self {
        case .devices(let lines), .types(let lines), .sites(let lines): lines
        }
    }

    /// Nil when nothing is offline, or when the sentence is about something else.
    public init?(_ state: InstallationState, now: Date) {
        guard let home = state.home else { return nil }
        let scene = Scene(state, home, now: now)
        guard !scene.speaksForItself, scene.offline > 0 else { return nil }
        if scene.sites.count > 1 {
            self = .sites(Self.sites(scene))
        } else if !scene.outage.byType.isEmpty {
            self = .types(Self.types(scene.outage.byType))
        } else if !scene.recent.isEmpty {
            self = .devices(Self.devices(scene))
        } else {
            return nil
        }
    }

    /// What is offline too, but not part of the sentence. It has a site when the line leads to one. An old state is told
    /// as it was then.
    public static func others(_ state: InstallationState, _ context: RowContext) -> [OtherOutage] {
        guard let home = state.home else { return [] }
        let isOld = state.isHomeOld(at: context.now)
        let now = isOld ? home.at : context.now
        let scene = Scene(state, home, now: now)
        func verb(_ count: Int) -> String { isOld ? wasOrWere(count) : isOrAre(count) }
        var lines: [OtherOutage] = []
        if scene.longer.count == 1, let at = scene.longer[0].changedAt {
            let length = lengthText(from: at, to: now)
            lines.append(OtherOutage(text: "\(scene.longer[0].name) \(verb(1)) offline for \(length)", site: nil))
        } else if !scene.longer.isEmpty {
            lines.append(OtherOutage(text: "\(scene.longer.count) more devices \(verb(2)) offline for days", site: nil))
        }
        guard !scene.alerts.isEmpty, !scene.isCut else { return lines }
        return lines
            + scene.outage.bySite.compactMap { group in
                guard let site = group.name, !scene.sites.contains(site) else { return nil }
                let devices = counted(group.count, "device", context.formats)
                return OtherOutage(text: "\(devices) \(verb(group.count)) offline at \(site)", site: site)
            }
    }

    private static func sites(_ scene: Scene) -> [FailureLine] {
        let drawn = scene.drawnSites
        let lines = drawn.map { site in
            let count = scene.outage.offline(at: site)
            let steps = scene.since(at: site).map { [FailureStep(at: $0, count: count)] } ?? []
            return FailureLine(name: site, count: count, whole: scene.outage.sizes[site], steps: steps)
        }
        .sorted { ($0.steps.first?.at ?? .distantFuture) < ($1.steps.first?.at ?? .distantFuture) }
        let more = scene.sites.count - drawn.count
        if more == 0 { return lines }
        let rest = scene.offline - lines.reduce(0) { $0 + $1.count }
        return lines + [FailureLine(name: "\(more) more \(more == 1 ? "site" : "sites")", count: rest)]
    }

    private static func types(_ counts: [Counted]) -> [FailureLine] {
        countedByWord(counts).map { FailureLine(name: capitalized($0.word), count: $0.count) }
    }

    private static func devices(_ scene: Scene) -> [FailureLine] {
        let first = scene.first
        let known = Set(first.map(\.uid))
        let later = scene.recent.filter { !known.contains($0.uid) }
            .sorted { left, right in
                let (one, other) = (left.changedAt.map(minute) ?? .max, right.changedAt.map(minute) ?? .max)
                return (one, left.name) < (other, right.name)
            }
        var groups: [(word: String, devices: [DeviceState])] = []
        for device in later {
            let word = typeWord(device.type)
            if let place = groups.firstIndex(where: { $0.word == word }) {
                groups[place].devices.append(device)
            } else {
                groups.append((word, [device]))
            }
        }
        func steps(_ devices: [DeviceState]) -> [FailureStep] {
            devices.compactMap(\.changedAt).map { FailureStep(at: $0, count: 1) }
        }
        return first.map { FailureLine(name: $0.name, count: 1, steps: steps([$0]), isFirst: true) }
            + groups.map { word, devices in
                FailureLine(
                    name: devices.count == 1 ? devices[0].name : "\(devices.count) \(word)", count: devices.count,
                    steps: steps(devices))
            }
    }
}

public struct OtherOutage: Equatable, Identifiable, Sendable {
    public let text: String
    public let site: String?
    public var id: String { text }
}

/// All devices by their type, for a Home without an outage.
public struct DeviceTypes: Equatable, Sendable {
    public struct Line: Equatable, Identifiable, Sendable {
        public let name: String
        public let count: Int
        public var id: String { name }
    }

    /// The largest first. Those without a word of their own are the last line.
    public let lines: [Line]

    /// Nil when no type is known.
    public init?(_ state: InstallationState) {
        let all = countedByWord(state.home?.byType ?? [])
        let known = all.filter { $0.word != otherDevices }.sorted { $0.count > $1.count }
        guard !known.isEmpty else { return nil }
        let others = all.filter { $0.word == otherDevices }.map { Line(name: "Other devices", count: $0.count) }
        lines = known.map { Line(name: capitalized($0.word), count: $0.count) } + others
    }
}

/// Types that have no word of their own are one line.
private func countedByWord(_ counts: [Counted]) -> [(word: String, count: Int)] {
    counts.reduce(into: []) { lines, group in
        let word = typeWord(group.name)
        if let place = lines.firstIndex(where: { $0.word == word }) {
            lines[place].count += group.count
        } else {
            lines.append((word, group.count))
        }
    }
}
