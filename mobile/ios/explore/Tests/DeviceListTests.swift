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
    }

    /// The last groups are missing when there are too many of them.
    @Test func aSiteThatMayHaveMoreDevicesHasNoWhole() throws {
        let all = DeviceCounts([["availability": .string("available"), "devices": .integer(9000)]])
        let tally = try #require(DeviceTally(many + [group("Porto", "unavailable", 3)], all: all))
        #expect(tally.sites[0].text(context.formats) == "3 offline")
        #expect(tally.title(of: .all, at: nil, context.formats) == "All 9,000")
        #expect(tally.title(of: .all, at: "Porto", context.formats) == "All")
    }

    @Test func devicesWithoutASiteStandLast() throws {
        let tally = try #require(DeviceTally([group("Unknown", "unavailable", 5), group("Porto", "available", 2)]))
        #expect(tally.sites.map(\.name) == ["Porto", "Without a site"])
        // They are offline too, so that no title may name a site.
        let row = try #require(
            ExploreList.devices.pages.rows([["availability_state": .string("unavailable")]], context).first)
        let groups = DeviceGroup.groups([row], isWhole: true, .offline, at: nil, tally, context)
        #expect(groups.map(\.title) == ["Offline"])
    }

    @Test func aSegmentThatHasBecomeEmptyIsNotShown() throws {
        let tally = try #require(DeviceTally([group("Porto", "unknown", 1), group("Porto", "available", 1)]))
        #expect(tally.segment(.offline, at: nil) == .all && tally.segment(.unknown, at: "Porto") == .unknown)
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
