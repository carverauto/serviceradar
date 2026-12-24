import Foundation
import ServiceRadarCore
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

/// What the shared scenarios of the tab Devices do not have.
@Suite struct DeviceListTests {
    private func group(_ site: String, _ state: String, _ count: Int64) -> SRQLRow {
        ["tags.site": .string(site), "availability": .string(state), "devices": .integer(count)]
    }

    private var many: [SRQLRow] { (1...14).map { group("Site \($0)", "available", Int64(100 - $0)) } }

    @Test func moreSitesWithTroubleAreNotCalledOnline() throws {
        #expect(try #require(DeviceTally(many)).moreSites(context.formats) == "2 more sites, all online")
        #expect(try #require(DeviceTally(many.dropLast())).moreSites(context.formats) == "1 more site")
        let troubled = (1...13).map { group("Site \($0)", "unavailable", 1) } + [group("Site 14", "unknown", 1)]
        #expect(try #require(DeviceTally(troubled)).moreSites(context.formats) == "2 more sites")
        let unknown = many + [group("Site 15", "unknown", 1)]
        #expect(try #require(DeviceTally(unknown)).moreSites(context.formats) == "3 more sites")
    }

    /// Nobody has to look at a site only because a device there was never checked.
    @Test func aSiteWithUnknownDevicesIsNotInTrouble() throws {
        let tally = try #require(DeviceTally(many + [group("Porto", "unknown", 3), group("Oslo", "unavailable", 1)]))
        #expect(tally.sites.filter(\.hasTrouble).map(\.name) == ["Oslo"])
        #expect(tally.sites.last?.name == "Porto" && tally.sites.last?.text(context.formats) == "3 of 3 unknown")
    }

    /// The last groups are missing when there are too many of them.
    @Test func aSiteThatMayHaveMoreDevicesHasNoWhole() throws {
        let all = DeviceCounts([["availability": .string("available"), "devices": .integer(9000)]])
        let tally = try #require(DeviceTally(many + [group("Porto", "unavailable", 3)], all: all))
        #expect(tally.sites[0].text(context.formats) == "3 offline")
        func titles(_ site: String?) -> [String] {
            DeviceSegment.allCases.map { $0.title(tally.count($0, at: site), context.formats) }
        }
        #expect(titles(nil) == ["Online 9,000", "Offline 0", "All 9,000"])
        // Nobody knows whether devices are online there, so the tab does not begin with another segment.
        #expect(titles("Porto") == ["Online", "Offline 3", "All"])
        #expect(DeviceChoice(site: "Porto").shown(tally) == .online)
    }

    @Test func devicesWithoutASiteStandLast() throws {
        let tally = try #require(DeviceTally([group("Unknown", "unavailable", 5), group("Porto", "available", 2)]))
        #expect(tally.sites.map(\.name) == ["Porto", "Without a site"])
    }

    @Test func withoutAChoiceTheFirstSegmentWithDevicesIsShown() {
        func shown(_ states: String...) -> DeviceSegment {
            DeviceChoice().shown(DeviceTally(states.map { group("Porto", $0, 1) }))
        }
        #expect(shown("available", "unavailable", "unknown") == .online)
        #expect(shown("unavailable", "unknown") == .offline)
        #expect(shown("unknown") == .all)
        #expect(shown() == .all)
        #expect(DeviceChoice().shown(nil) == .online)
    }

    @Test func onlyASegmentThatHasBecomeEmptyIsLeft() throws {
        let some = try #require(DeviceTally([group("Porto", "unavailable", 1), group("Porto", "available", 1)]))
        let calm = try #require(DeviceTally([group("Porto", "available", 2)]))
        let offline = DeviceChoice(site: "Porto", segment: .offline)
        #expect(offline.after(some, some) == offline)
        #expect(offline.after(some, calm) == DeviceChoice(site: "Porto", segment: .online))
        // The user chose it when it was empty, or when nobody knew.
        #expect(offline.after(calm, calm) == offline)
        #expect(offline.after(nil, calm) == offline)
        let elsewhere = try #require(DeviceTally([group("Oslo", "unavailable", 1)]))
        #expect(offline.after(some, elsewhere) == DeviceChoice(segment: .offline))
    }

    @Test func theSegmentThatTheTabBeganWithStays() {
        func counts(_ states: String...) -> DeviceTally? { DeviceTally(states.map { group("Porto", $0, 1) }) }
        let offline = DeviceChoice().after(nil, counts("unavailable", "unknown"))
        #expect(offline == DeviceChoice(segment: .offline))
        #expect(offline.after(counts("unavailable"), counts("unavailable", "available")) == offline)
        let all = DeviceChoice().after(nil, counts("unknown"))
        #expect(all == DeviceChoice(segment: .all))
        #expect(all.after(counts("unknown"), counts("unknown", "available")) == all)
        // Nothing stays of it without any device.
        #expect(offline.after(nil, counts()) == DeviceChoice())
    }

    @Test(
        arguments: [
            ("host01", "host01.example.com", "host01"), ("host01", "host010.example.com", "host010.example.com"),
            (nil, "host01.example.com", "host01.example.com"), ("host01", nil, "host01"), (nil, nil, "192.0.2.1"),
        ] as [(String?, String?, String)])
    func aNameLosesOnlyItsDomain(name: String?, hostname: String?, shown: String) {
        let row: SRQLRow = [
            "name": name.map(JSONValue.string) ?? .null, "hostname": hostname.map(JSONValue.string) ?? .null,
            "ip": .string("192.0.2.1"),
        ]
        #expect(deviceName(row) == shown)
    }
}
