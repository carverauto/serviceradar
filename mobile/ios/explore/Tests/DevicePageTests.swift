import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

/// What the shared scenarios of the page of a device do not have.
@Suite struct DevicePageTests {
    // MARK: Availability

    private func time(_ daysAgo: Double) -> JSONValue {
        .string((context.now - daysAgo * 86400).formatted(.iso8601))
    }

    private func change(_ from: String, _ since: Double?, _ changed: Double) -> SRQLRow {
        ["from_state": .string(from), "from_since": since.map(time) ?? .null, "changed_at": time(changed)]
    }

    private func device(_ state: String, _ since: Double?) -> SRQLRow {
        ["availability_state": .string(state), "availability_changed_at": since.map(time) ?? .null]
    }

    @Test func timeThatNobodyKnowsIsNotOnline() throws {
        let changes = [change("unavailable", 2, 1), change("available", nil, 2)]
        let uptime = try #require(DeviceUptime(device("available", 1), changes: changes, now: context.now))
        #expect(uptime.spans.map(\.standing) == [.unknown, .offline, .online])
        #expect(uptime.title == "50% online in the known 2 days" && uptime.detail == "1 outage, unknown for 5 days")
        #expect(DeviceUptime(device("available", nil), changes: [], now: context.now) == nil)
    }

    /// The server gives the newest 100 changes. The time before the last of them is not known.
    @Test func aCutHistoryDoesNotReachBackToTheStart() throws {
        let changes = (1...100).map { (index: Int) -> SRQLRow in
            let day = Double(index) / 100
            return change(index % 2 == 0 ? "available" : "unavailable", day + 0.01, day)
        }
        func first(_ changes: [SRQLRow]) throws -> DeviceUptime.Span {
            try #require(DeviceUptime(device("available", 0.01), changes: changes, now: context.now)).spans[0]
        }
        #expect(try abs(context.now.timeIntervalSince(first(changes).to) - 86400) < 1)
        #expect(try abs(context.now.timeIntervalSince(first(changes.dropLast()).to) - 86400) < 1)
        let old = changes.dropLast() + [change("available", 30, 1)]
        #expect(try first(Array(old)).standing == .unknown)
    }

    @Test func onlyADeviceWithoutAnOutageIsOnlineAllTheTime() throws {
        let changes = [change("unavailable", 3.0002, 3), change("available", 30, 3.0002)]
        let short = try #require(DeviceUptime(device("available", 3), changes: changes, now: context.now))
        #expect(short.title == "99.9% online in 7 days")
        let none = try #require(DeviceUptime(device("available", 30), changes: [], now: context.now))
        #expect(none.title == "100% online in 7 days" && none.detail == nil)
    }

    // MARK: Ports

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

    /// The first 200 say nothing about the others.
    @Test func aDeviceWithMorePortsThanTheAppKnowsHasNoGroups() throws {
        let down: SRQLRow = ["if_oper_status": .integer(2), "favorited": .bool(true)]
        let many = try ports((1...200).map { port($0) })
        #expect(many.groups.isEmpty && many.title == "200 of the first 200 ports are up")
        #expect(many.drawn.count == 48)
        let faulty = try ports((1...200).map { port($0, $0 < 3 ? down : [:]) }, errors: [value(9, 1)])
        #expect(faulty.title == "2 of the first 200 ports are down, 1 has errors")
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

    // MARK: Measures

    @Test func aMomentWithoutAMeasurementHasNone() {
        let times = ["12:00", "11:45", "11:30", "10:00"]
        let samples = DeviceMeasure.usage(.cpu).samples(
            zip(times, [7, 6, 6, 5]).map { value(0, $1, at: "2026-06-12T\($0):00Z") }.map { row in
                row.merging(["series": .string("cpu.usage_percent")]) { $1 }
            })
        func at(_ minutesAgo: Double?) -> Double? {
            let moment = minutesAgo.map { context.now - $0 * 60 }
            return DeviceMeasure.sample(at: moment, in: samples, .last24Hours).flatMap(\.value)
        }
        #expect(at(nil) == 7 && at(6) == 7 && at(60) == nil && at(118) == 5)
    }
}
