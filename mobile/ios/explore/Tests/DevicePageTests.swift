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

    // MARK: Measures

    private func value(_ index: Int, _ value: Double, at: String = "2026-06-12T12:00:00Z") -> SRQLRow {
        ["series": .string("\(index)"), "value": .number(value), "timestamp": .string(at)]
    }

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
