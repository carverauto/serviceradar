import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What a port of a device does. Those that are not up have their groups in this order.
public enum PortStanding: String, CaseIterable, Sendable {
    case up = "Up"
    case errors = "Up, errors in the last hour"
    /// It is expected to have a link.
    case down = "Down"
    /// Nothing is connected, and nobody said that something should be.
    case noLink = "No link"
    case off = "Switched off"
    case unknown = "Unknown"
}

/// A port, and what it carries.
public struct DevicePort: Equatable, Identifiable, Sendable {
    public let id: String
    /// By which its counters know it.
    public let index: Int64?
    public let name: String
    public let alias: String?
    public let standing: PortStanding
    public let isPhysical: Bool
    /// The part of its speed that is used, from 0 to 1. Nil without a measurement or without a speed.
    public let load: Double?
    /// In bits per second, in the direction that carries more.
    let rate: Double?
    let speed: Double?
    /// What a tap opens.
    public let row: SRQLRow

    init(_ row: SRQLRow, rate bytes: Double?, hasErrors: Bool) {
        index = row.integer("if_index")
        name = row.first("if_name", "if_descr", "interface_uid") ?? noValue
        alias = row.text("if_alias")
        id = row.text("interface_uid") ?? name
        isPhysical = row.text("interface_kind") == "physical"
        let (speed, rate) = (row.speedInBits, bytes.map { $0 * 8 })
        load = rate.flatMap { rate in speed.map { min(1, rate / $0) } }
        self.speed = speed
        self.rate = rate
        self.row = row
        let isExpected = alias != nil || row.bool("favorited") == true
        standing =
            switch (row.integer("if_admin_status"), row.integer("if_oper_status")) {
            case (2, _): .off
            case (_, 2): isExpected ? .down : .noLink
            case (_, 1): hasErrors ? .errors : .up
            default: .unknown
            }
    }

    var isUp: Bool { standing == .up || standing == .errors }

    /// "60%", or "0 bit/s" for a port without a speed. Nil when nothing passes through it now.
    public var value: String? {
        guard isUp else { return nil }
        guard let load else { return rate.map(bitRateText) }
        let percent = load * 100
        return percent > 0 && percent < 1 ? "under 1%" : "\(Int(percent.rounded()))%"
    }

    /// Below its name: what its administrator calls it, and its state in a list where the ports have several.
    public func detail(namesState: Bool) -> String? {
        namesState ? [standing.rawValue, alias].compactMap(\.self).joined(separator: ", ") : alias
    }

    /// "603.3 Mbit/s of 1 Gbit/s"
    public var below: String? {
        guard isUp, load != nil, let rate, let speed else { return nil }
        return "\(bitRateText(rate)) of \(bitRateText(speed))"
    }
}

/// The ports of a device.
public struct DevicePorts: Equatable, Sendable {
    public struct Group: Equatable, Identifiable, Sendable {
        /// Nil for a list that is not in parts.
        public let title: String?
        public let ports: [DevicePort]
        public var id: String { title ?? "" }
    }

    /// The newest rate by the `if_index` of a port, in bytes per second, and the ports with errors.
    private struct Loads: Equatable, Sendable {
        let received, sent: [String: Double]
        let faulty: Set<String>

        func port(_ row: SRQLRow) -> DevicePort {
            let index = row.text("if_index") ?? ""
            return DevicePort(
                row, rate: [received[index], sent[index]].compactMap(\.self).max(), hasErrors: faulty.contains(index))
        }
    }

    public static let mostDrawn = 48
    static let mostBusy = 3
    /// So few need no drawing and no page of their own.
    static let few = 3

    /// By their number.
    public private(set) var ports: [DevicePort]
    /// The device has more ports than the app knows.
    public let isCut: Bool
    /// What was read before the device stopped answering.
    public let isOfThePast: Bool
    /// "As of 11:42" for a device that does not answer.
    public let age: String?
    private let loads: Loads

    /// For the list: how old the numbers are.
    public var state: String? { age ?? (loads.received.isEmpty && loads.sent.isEmpty ? nil : "Load now") }

    /// Whether the device can have more ports than this first answer.
    public static func mayLack(_ rows: [SRQLRow]) -> Bool { rows.count >= PartQuery.mostPorts }

    /// `received` and `sent` are nil without an answer. A port has a load only with both. Nil without a port.
    public init?(
        _ rows: [SRQLRow], received: [SRQLRow]? = nil, sent: [SRQLRow]? = nil, errors: [SRQLRow] = [], isOffline: Bool,
        _ context: RowContext
    ) {
        if rows.isEmpty { return nil }
        let isWhole = received != nil && sent != nil
        loads = Loads(
            received: Self.newest(isWhole ? received ?? [] : []), sent: Self.newest(isWhole ? sent ?? [] : []),
            faulty: Set(errors.filter { ($0.number("value") ?? 0) > 0 }.compactMap { $0.text("series") }))
        isCut = Self.mayLack(rows)
        isOfThePast = isOffline
        ports = rows.map(loads.port)
        let last = isOffline ? rows.compactMap { $0.time("timestamp") }.max() : nil
        age = last.map { Self.age($0, context) }
    }

    /// With the rows of other pages in place of the first ones. A row that comes again counts once.
    public func with(_ rows: [SRQLRow]) -> Self {
        var next = self
        var seen: Set<String> = []
        next.ports = rows.map(loads.port).filter { seen.insert($0.id).inserted }
        return next
    }

    /// Of what was read before the device went offline.
    static func age(_ at: Date, _ context: RowContext) -> String { "As of \(context.moment(at))" }

    /// The last value of each port.
    private static func newest(_ rows: [SRQLRow]) -> [String: Double] {
        var newest: [String: (at: Date, value: Double)] = [:]
        for row in rows {
            guard let name = row.text("series"), let at = row.time("timestamp"), let value = row.number("value"),
                newest[name].map({ $0.at < at }) ?? true
            else { continue }
            newest[name] = (at, value)
        }
        return newest.mapValues(\.value)
    }

    // MARK: The page of the device

    public var isFew: Bool { !isCut && ports.count <= Self.few }

    /// Those that a drawing shows, by their number. Empty when none is known to be a real port.
    public var drawn: [DevicePort] { Array(ports.filter(\.isPhysical).prefix(Self.mostDrawn)) }

    /// Those with a row there: the ones that carry most now, or all of a few, first those that are up.
    public var onPage: [DevicePort] {
        if isFew { return [PortChoice.up, .down].flatMap(groups).flatMap(\.ports) }
        let busy = ports.enumerated().filter { $0.element.isUp && ($0.element.load ?? 0) > 0 }
        return busy.sorted { left, right in
            (right.element.load ?? 0, left.offset) < (left.element.load ?? 0, right.offset)
        }
        .prefix(Self.mostBusy).map(\.element)
    }

    /// "36 of 48 ports are up", or "29 of 48 ports are up, 4 unknown". It counts what a cable can go into, and all ports
    /// when the only such one is down, because the `faults` have its name already.
    public var title: String {
        let physical = ports.filter(\.isPhysical)
        let isInFaults = !isFew && physical.count == 1 && physical[0].standing == .down
        let counted = physical.isEmpty || isInFaults ? ports : physical
        let one = isCut || counted.count > 1 ? nil : counted[0]
        let unknown = counted.count { $0.standing == .unknown }
        if unknown == counted.count { return "The state of \(one?.name ?? whole(counted)) \(be(1)) unknown" }
        if let one { return "\(one.name) \(sentenceEnd(one.standing))" }
        let up = counted.count(where: \.isUp)
        return "\(up) of \(whole(counted)) \(be(up)) up" + (unknown > 0 ? ", \(unknown) unknown" : "")
    }

    /// "2 ports are down, 2 have errors", of all ports. Nil without a fault, and when the few rows say it.
    public var faults: String? {
        let (down, faulty) = (ports.filter { $0.standing == .down }, ports.filter { $0.standing == .errors })
        if isFew || down.isEmpty && faulty.isEmpty { return nil }
        func subject(_ those: [DevicePort], isFirst: Bool) -> String {
            if isCut { return isFirst ? "\(those.count) of \(whole(ports))" : "\(those.count)" }
            return those.count == 1 ? those[0].name : "\(those.count)\(isFirst ? " ports" : "")"
        }
        var parts: [String] = []
        if !down.isEmpty { parts.append("\(subject(down, isFirst: true)) \(be(down.count)) down") }
        if !faulty.isEmpty {
            let have = isOfThePast ? "had" : faulty.count == 1 ? "has" : "have"
            parts.append("\(subject(faulty, isFirst: down.isEmpty)) \(have) errors")
        }
        return parts.joined(separator: ", ")
    }

    /// "48 ports", or "the first 200 ports" when the device has more.
    private func whole(_ counted: [DevicePort]) -> String { "\(isCut ? "the first " : "")\(counted.count) ports" }

    private func be(_ count: Int) -> String {
        isOfThePast ? count == 1 ? "was" : "were" : isOrAre(count)
    }

    private func sentenceEnd(_ standing: PortStanding) -> String {
        switch standing {
        case .down: "\(be(1)) down"
        case .noLink: isOfThePast ? "had no link" : "has no link"
        case .off: "\(be(1)) switched off"
        case .up, .errors, .unknown: "\(be(1)) up"
        }
    }

    // MARK: The page of all ports

    /// What it opens on. A port that the app does not know can be up, and the server finds it.
    public var firstChoice: PortChoice { isCut || ports.contains(where: \.isUp) ? .up : .down }

    /// Where the `faults` are.
    public var choiceOfFaults: PortChoice { ports.contains { $0.standing == .down } ? .down : .up }

    /// "Up 38", or "Up" when nobody knows how many there are.
    public func title(of choice: PortChoice, _ formats: Formats) -> String {
        isCut ? choice.rawValue : "\(choice.rawValue) \(formats.count(ports.count(where: choice.has)))"
    }

    /// The ports as they are on the front of the device. Those that are not up are in groups, because one that nobody
    /// uses is no fault. A device with more ports than the app knows has them in the order of the server.
    public func groups(_ choice: PortChoice) -> [Group] {
        let those = ports.filter(choice.has)
        if those.isEmpty { return [] }
        if isCut { return [Group(title: nil, ports: those)] }
        guard choice == .down else { return [Group(title: nil, ports: Self.inOrder(those))] }
        let byStanding = Dictionary(grouping: Self.inOrder(those), by: \.standing)
        return PortStanding.allCases.compactMap { standing in
            byStanding[standing].map { Group(title: standing.rawValue, ports: $0) }
        }
    }

    /// Its ports have several states, and no title says which.
    public func namesState(_ choice: PortChoice) -> Bool { choice == .all || choice == .down && isCut }

    /// What stands in place of the ports.
    public func emptyText(_ choice: PortChoice) -> String {
        choice == .all ? "No ports are known." : "No port \(be(1)) \(choice == .up ? "up" : "down")."
    }

    /// What the server cannot find.
    public func note(_ choice: PortChoice) -> String? {
        isCut && choice == .down ? "Ports that never reported a state are only under All." : nil
    }

    /// First those that a cable can go into, each by its name.
    private static func inOrder(_ ports: [DevicePort]) -> [DevicePort] {
        ports.map { (rank: $0.isPhysical ? 0 : 1, name: NaturalName($0.name), port: $0) }
            .sorted { left, right in
                (left.rank, left.name, left.port.index ?? .max) < (right.rank, right.name, right.port.index ?? .max)
            }
            .map(\.port)
    }
}

extension SRQLRow {
    /// Nil when it is not known. 0 stands for that too.
    var speedInBits: Double? { [number("speed_bps"), number("if_speed")].compactMap(\.self).first { $0 > 0 } }
}

/// "603.3 Mbit/s"
func bitRateText(_ bits: Double) -> String {
    let units = [(1e9, "Gbit/s"), (1e6, "Mbit/s"), (1e3, "kbit/s")]
    let (size, unit) = units.first { bits >= $0.0 } ?? (1, "bit/s")
    return "\(numberText((bits / size * 10).rounded() / 10)) \(unit)"
}
