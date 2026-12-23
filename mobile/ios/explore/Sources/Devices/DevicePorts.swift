import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import ServiceRadarDrawing

/// What a port of a device does.
public enum PortStanding: String, CaseIterable, Sendable {
    case down = "Down"
    case errors = "Errors in the last hour"
    case up = "Up"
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

    /// "603.3 Mbit/s of 1 Gbit/s"
    public var below: String? {
        guard isUp, load != nil, let rate, let speed else { return nil }
        return "\(bitRateText(rate)) of \(bitRateText(speed))"
    }
}

/// The ports of a device.
public struct DevicePorts: Equatable, Sendable {
    public struct Group: Equatable, Identifiable, Sendable {
        public let standing: PortStanding
        public let ports: [DevicePort]
        public var id: PortStanding { standing }
        public var title: String { standing.rawValue }
    }

    public static let mostDrawn = 48
    static let mostFaults = 4

    /// By their number.
    public let ports: [DevicePort]
    /// The device has more ports than the app knows.
    public let isCut: Bool
    /// What was read before the device stopped answering.
    public let isOfThePast: Bool
    /// "As of 11:42" for a device that does not answer.
    public let age: String?
    private let hasLoad: Bool

    /// For the list: how old the numbers are.
    public var state: String? { age ?? (hasLoad ? "Load now" : nil) }

    /// `received` and `sent` are nil without an answer. A port has a load only with both. Nil without a port.
    public init?(
        _ rows: [SRQLRow], received: [SRQLRow]? = nil, sent: [SRQLRow]? = nil, errors: [SRQLRow] = [], isOffline: Bool,
        _ context: RowContext
    ) {
        if rows.isEmpty { return nil }
        let isWhole = received != nil && sent != nil
        let (received, sent) = (Self.newest(isWhole ? received ?? [] : []), Self.newest(isWhole ? sent ?? [] : []))
        let faulty = Set(errors.filter { ($0.number("value") ?? 0) > 0 }.compactMap { $0.text("series") })
        isCut = rows.count >= PartQuery.mostPorts
        isOfThePast = isOffline
        ports = rows.map { row in
            let index = row.text("if_index") ?? ""
            return DevicePort(
                row, rate: [received[index], sent[index]].compactMap(\.self).max(), hasErrors: faulty.contains(index))
        }
        hasLoad = !received.isEmpty || !sent.isEmpty
        let last = isOffline ? rows.compactMap { $0.time("timestamp") }.max() : nil
        age = last.map { Self.age($0, context) }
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

    /// Those that a drawing shows, by their number. Empty when none is known to be a real port.
    public var drawn: [DevicePort] { Array(ports.filter(\.isPhysical).prefix(Self.mostDrawn)) }

    /// The first ones that have a row below the drawing: those that are down before those with errors.
    public var faults: [DevicePort] {
        let faults = [PortStanding.down, .errors].flatMap { standing in ports.filter { $0.standing == standing } }
        return Array(faults.prefix(Self.mostFaults))
    }

    /// "2 ports are down, 2 have errors", or "29 of 48 ports are up, 4 unknown".
    public var title: String {
        let physical = ports.filter(\.isPhysical)
        let counted = physical.isEmpty ? ports : physical
        func of(_ standing: PortStanding) -> [DevicePort] { counted.filter { $0.standing == standing } }
        let (down, faulty) = (of(.down), of(.errors))
        let all = isCut ? "the first \(counted.count) ports" : "\(counted.count) ports"
        func subject(_ ports: [DevicePort], isFirst: Bool) -> String {
            if isCut { return isFirst ? "\(ports.count) of \(all)" : "\(ports.count)" }
            return ports.count == 1 ? ports[0].name : "\(ports.count)\(isFirst ? " ports" : "")"
        }
        var parts: [String] = []
        if !down.isEmpty { parts.append("\(subject(down, isFirst: true)) \(be(down.count)) down") }
        if !faulty.isEmpty {
            let have = isOfThePast ? "had" : faulty.count == 1 ? "has" : "have"
            parts.append("\(subject(faulty, isFirst: down.isEmpty)) \(have) errors")
        }
        if !parts.isEmpty { return parts.joined(separator: ", ") }
        let unknown = of(.unknown).count
        if unknown == counted.count {
            return "The state of \(unknown == 1 ? counted[0].name : all) \(isOfThePast ? "was" : "is") unknown"
        }
        if counted.count == 1 { return "\(counted[0].name) \(sentenceEnd(counted[0].standing))" }
        let up = counted.count(where: \.isUp)
        return "\(up) of \(all) \(be(up)) up" + (unknown > 0 ? ", \(unknown) unknown" : "")
    }

    private func be(_ count: Int) -> String {
        isOfThePast ? count == 1 ? "was" : "were" : isOrAre(count)
    }

    private func sentenceEnd(_ standing: PortStanding) -> String {
        switch standing {
        case .noLink: isOfThePast ? "had no link" : "has no link"
        case .off: "\(be(1)) switched off"
        case .up, .errors, .down, .unknown: "\(be(1)) up"
        }
    }

    /// The faults first, then those that carry most. Empty when the app does not know all ports.
    public var groups: [Group] {
        if isCut { return [] }
        let byStanding = Dictionary(grouping: ports, by: \.standing)
        return PortStanding.allCases.compactMap { standing in
            byStanding[standing].map { ports in
                Group(standing: standing, ports: standing == .up || standing == .errors ? Self.byLoad(ports) : ports)
            }
        }
    }

    private static func byLoad(_ ports: [DevicePort]) -> [DevicePort] {
        ports.enumerated().sorted { left, right in
            (right.element.load ?? -1, left.offset) < (left.element.load ?? -1, right.offset)
        }
        .map(\.element)
    }

    /// For the page of the device.
    public func busiest(_ count: Int) -> [DevicePort] {
        Array(Self.byLoad(ports.filter { ($0.load ?? 0) > 0 && $0.isUp }).prefix(count))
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
