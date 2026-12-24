import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

/// What the shared scenarios of the ports of a device do not have.
@Suite struct DevicePortsTests {
    private func port(_ index: Int64, _ more: SRQLRow = [:]) -> SRQLRow {
        let row: SRQLRow = [
            "interface_uid": .string("ifindex:\(index)"), "if_index": .integer(index),
            "if_name": .string("eth\(index)"),
            "interface_kind": .string("physical"), "if_admin_status": .integer(1), "if_oper_status": .integer(1),
            "speed_bps": .integer(1000),
        ]
        return row.merging(more) { $1 }
    }

    private func value(_ index: Int, _ value: Double, at: String = "2026-06-12T12:00:00Z") -> SRQLRow {
        ["series": .string("\(index)"), "value": .number(value), "timestamp": .string(at)]
    }

    private func ports(
        _ rows: [SRQLRow], in received: [SRQLRow] = [], out sent: [SRQLRow] = [], errors: [SRQLRow] = [],
        isOffline: Bool = false
    ) throws -> DevicePorts {
        try #require(
            DevicePorts(rows, received: received, sent: sent, errors: errors, isOffline: isOffline, context))
    }

    @Test(
        arguments: [
            (2, 2, "ap-03", .off), (1, 2, "ap-03", .down), (1, 2, nil, .noLink), (1, 7, "ap-03", .unknown),
            (nil, 1, nil, .up),
        ] as [(Int64?, Int64, String?, PortStanding)])
    func aPortIsAFaultOnlyWhenItIsExpectedToBeUp(admin: Int64?, state: Int64, alias: String?, wanted: PortStanding)
        throws
    {
        let row = port(
            1,
            [
                "if_admin_status": admin.map(JSONValue.integer) ?? .null, "if_oper_status": .integer(state),
                "if_alias": alias.map(JSONValue.string) ?? .null,
            ])
        #expect(try ports([row], errors: [value(1, 0.5)]).ports[0].standing == (wanted == .up ? .errors : wanted))
        #expect(try ports([row]).ports[0].standing == wanted)
    }

    @Test func theLoadIsTheLargerDirectionOfTheNewestAnswer() throws {
        func ports(_ rows: [SRQLRow], in received: [SRQLRow]? = [], out sent: [SRQLRow]? = []) throws -> DevicePorts {
            try #require(DevicePorts(rows, received: received, sent: sent, isOffline: false, context))
        }
        let received = [value(1, 100, at: "2026-06-12T11:45:00Z"), value(1, 10)]
        let busy = try ports([port(1)], in: received, out: [value(1, 50)]).ports[0]
        #expect(busy.value == "40%" && busy.below == "400 bit/s of 1 kbit/s")
        #expect(try ports([port(1)], in: [value(1, 0.5)]).ports[0].value == "under 1%")
        #expect(try ports([port(1, ["speed_bps": .integer(0)])], in: [value(1, 0)]).ports[0].value == "0 bit/s")
        #expect(try ports([port(1)]).ports[0].value == nil)
        // Half of the answer could be the smaller half.
        let half = try ports([port(1)], in: [value(1, 50)], out: nil)
        #expect(half.ports[0].value == nil && half.state == nil)
    }

    /// Its page has only its row.
    @Test(
        arguments: [
            (1, "ethernetCsmacd", "Up, 1 kbit/s", "Ethernet"), (2, "l2vlan", "No link", "VLAN"),
            (7, "atmLane", "Unknown", "atmLane"),
        ] as [(Int64, String, String, String)])
    func aPortSaysItsStateItsSpeedAndItsType(state: Int64, type: String, words: String, name: String) {
        let row = port(1, ["if_oper_status": .integer(state), "if_type_name": .string(type)])
        let view = InterfaceView(row, isOffline: false, context)
        #expect(view.state == words && view.fields.first { $0.label == "Type" }?.value == name)
    }

    /// Some counters exist only in a short form, and others only on servers.
    @Test func trafficIsMeasuredByTheBestCounters() {
        func count(_ name: String, _ minute: String, _ value: Double) -> SRQLRow {
            ["series": .string(name), "value": .number(value), "timestamp": .string("2026-06-12T\(minute):00Z")]
        }
        let rows = [
            count("ifHCInOctets", "11:45", 250_000), count("ifHCInOctets", "11:30", 125_000),
            count("ifInOctets", "11:45", 9), count("network.bytes_sent", "11:45", 125_000), count("other", "11:45", 1),
        ]
        func words(_ direction: Traffic, _ rows: [SRQLRow]) -> [String?] {
            direction.samples(rows).map { $0.value.map(Traffic.text) }
        }
        #expect(words(.received, rows) == ["1 Mbit/s", "2 Mbit/s"] && words(.sent, rows) == ["1 Mbit/s"])
        #expect(words(.received, [rows[4]]).isEmpty)
    }

    // MARK: The page of the device

    private let down: SRQLRow = ["if_oper_status": .integer(2), "favorited": .bool(true)]
    private let free: SRQLRow = ["if_oper_status": .integer(2)]
    private let off: SRQLRow = ["if_admin_status": .integer(2), "if_oper_status": .integer(2)]
    private let unknown: SRQLRow = ["if_oper_status": .null]

    /// The faults are one row, and only the ports that work have rows of their own.
    @Test func thePortsThatWorkStandBeforeTheFaults() throws {
        let rows = [
            port(1, down), port(2, down), port(3), port(4), port(5), port(6, off), port(7), port(8, unknown),
        ]
        let loads = [value(3, 5), value(4, 50), value(5, 10), value(7, 100)]
        let ports = try self.ports(rows, in: loads, errors: [value(5, 1)])
        #expect(ports.title == "4 of 8 ports are up, 1 unknown")
        #expect(ports.faults == "2 ports are down, eth5 has errors")
        #expect(ports.onPage.map(\.name) == ["eth7", "eth4", "eth5"])
        #expect(ports.firstChoice == .up && ports.choiceOfFaults == .down)
        let faulty = try self.ports([port(1, off)] + (3...5).map { port($0) }, errors: [value(3, 1), value(4, 1)])
        #expect(faulty.faults == "2 ports have errors" && faulty.choiceOfFaults == .up && faulty.onPage.isEmpty)
        let past = try self.ports(rows, isOffline: true)
        #expect(past.title == "4 of 8 ports were up, 1 unknown" && past.faults == "2 ports were down")
        #expect(try self.ports((1...4).map { port($0) }).faults == nil)
    }

    @Test func aFewPortsAreRowsWithTheOnesThatAreUpFirst() throws {
        let few = try ports([port(1, down), port(10), port(2)], in: [value(10, 50)])
        #expect(few.isFew && few.onPage.map(\.name) == ["eth2", "eth10", "eth1"] && few.faults == nil)
        #expect(try !ports((1...4).map { port($0) }).isFew)
    }

    @Test(
        arguments: [
            ([:], "eth1 is up", nil), (["if_oper_status": .integer(2)], "eth1 has no link", nil),
            // Once is enough for the same words.
            (["if_oper_status": .integer(2), "if_alias": .string("ap-03")], "4 of 5 ports are up", "eth1 is down"),
            (["if_admin_status": .integer(2)], "eth1 is switched off", nil),
            (["if_oper_status": .null], "The state of eth1 is unknown", nil),
        ] as [(SRQLRow, String, String?)])
    func oneRealPortHasItsName(more: SRQLRow, title: String, faults: String?) throws {
        let virtual = (2...5).map { port($0, ["interface_kind": .string("virtual")]) }
        let ports = try self.ports([port(1, more)] + virtual)
        #expect(ports.title == title && ports.faults == faults)
    }

    // MARK: The page of all ports

    @Test func namesStandInTheOrderOfTheirNumbers() {
        let names = [
            "1", "02", "10", "eth0", "eth0.5", "eth0.40", "eth0/1", "Gi1/0/1", "gi1/0/2", "Gi1/0/10", "Gi2/0/1",
            "vlan10",
        ]
        #expect(names.reversed().sorted { NaturalName($0) < NaturalName($1) } == names)
        // More digits than a number of the phone has.
        #expect(NaturalName("p99999999999999999999") < NaturalName("p100000000000000000000"))
        #expect(!(NaturalName("eth01") < NaturalName("eth1")) && !(NaturalName("eth1") < NaturalName("eth01")))
    }

    /// Every port is under exactly one of Up and Down, and what nobody uses has its own title.
    @Test func eachChoiceHasItsPortsInTheOrderOfTheFront() throws {
        let virtual: SRQLRow = ["if_name": .string("vlan1"), "interface_kind": .string("virtual")]
        let rows = [
            port(1, off), port(2, free), port(3, unknown), port(4, down), port(12), port(11, virtual), port(5),
            port(20, free),
        ]
        let ports = try self.ports(rows, in: [value(12, 100), value(5, 1)], errors: [value(5, 1)])
        func names(_ choice: PortChoice) -> [String] {
            ports.groups(choice).map { "\($0.title ?? "-"): \($0.ports.map(\.name).joined(separator: " "))" }
        }
        #expect(names(.up) == ["-: eth5 eth12 vlan1"])
        #expect(names(.down) == ["Down: eth4", "No link: eth2 eth20", "Switched off: eth1", "Unknown: eth3"])
        #expect(names(.all) == ["-: eth1 eth2 eth3 eth4 eth5 eth12 eth20 vlan1"])
        #expect(PortChoice.allCases.map { ports.title(of: $0, context.formats) } == ["Up 3", "Down 5", "All 8"])
        #expect(PortChoice.allCases.map(ports.namesState) == [false, false, true])
        let row = try #require(ports.groups(.all).first?.ports[4])
        #expect(row.detail(namesState: true) == "Up, errors in the last hour" && row.detail(namesState: false) == nil)
    }

    @Test func aDeviceWithoutAPortThatIsUpOpensOnDown() throws {
        let ports = try self.ports((1...4).map { port($0, free) })
        #expect(ports.firstChoice == .down && ports.groups(.up).isEmpty)
        #expect(ports.emptyText(.up) == "No port is up." && ports.title(of: .up, context.formats) == "Up 0")
        #expect(try self.ports((1...4).map { port($0) }, isOffline: true).emptyText(.down) == "No port was down.")
    }

    /// The first 200 say nothing about the others.
    @Test func aDeviceWithMorePortsThanTheAppKnowsHasNoCounts() throws {
        let many = try ports((1...200).map { port($0) })
        #expect(many.title == "200 of the first 200 ports are up" && many.drawn.count == 48)
        #expect(PortChoice.allCases.map { many.title(of: $0, context.formats) } == ["Up", "Down", "All"])
        // The cards at the front can be without a cable.
        #expect(try ports((1...200).map { port($0, free) }).firstChoice == .up)
        let faulty = try ports(
            (1...200).map { port($0, $0 < 3 ? down : [:]) }, in: [value(300, 50)], errors: [value(9, 1), value(300, 1)])
        #expect(faulty.faults == "2 of the first 200 ports are down, 1 has errors")
        // Other pages have the same loads and errors, and the order of the server.
        let page = faulty.with([port(300), port(7, unknown), port(6, free), port(300)])
        #expect(page.groups(.up).map { $0.ports.map(\.value) } == [["40%"]])
        #expect(page.groups(.up).first?.ports.first?.standing == .errors)
        #expect(page.groups(.down).map { $0.ports.map(\.name) } == [["eth7", "eth6"]] && page.namesState(.down))
        #expect(page.note(.down) != nil && page.note(.all) == nil && many.isCut && page.isCut)
    }
}
