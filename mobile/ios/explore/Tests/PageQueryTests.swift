import Foundation
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

@Suite struct PageQueryTests {
    private struct Example: Decodable { let id, text: String }

    /// The server parses and runs each of these texts, so writing them exactly proves the query.
    @Test func theAppWritesTheQueriesOfTheContract() throws {
        let device = "sr:00000000-0000-4000-8000-0000000000d1"
        let outage = AlertTime(stopped: try #require(Date(serverText: "2026-06-12T11:43:00Z")), now: context.now)
        var queries = [
            "devices_by_site": PartQuery.devicesBySiteAndState.text,
            "devices_offline_newest": PartQuery.devices(.offline, at: nil),
            "devices_offline_newest_of_site": PartQuery.devices(.offline, at: "SITE01"),
            "devices_unknown_newest": PartQuery.devices(.unknown, at: nil),
            "devices_unknown_newest_of_site": PartQuery.devices(.unknown, at: "SITE01"),
            "devices_of_site": PartQuery.devices(.all, at: "SITE01"),
            "device_history": PartQuery.changes(of: device).text,
            "device_alerts": PartQuery.openAlerts(ofAny: [device]).text,
            "device_last_replies": PartQuery.replyTimes(of: device, in: outage).text,
            "device_last_logs": PartQuery.lastLogs(of: device, in: outage).text,
            "device_ports": PartQuery.ports(of: device).text,
            "ports_up": PartQuery.ports(of: device, .up).text,
            "ports_not_up": PartQuery.ports(of: device, .down).text,
            "ports_all": PartQuery.ports(of: device, .all).text,
            "ports_load_in": PartQuery.received(byPortsOf: device).text,
            "ports_load_out": PartQuery.sent(byPortsOf: device).text,
            "ports_errors": PartQuery.errors(ofPortsOf: device).text,
            "cameras_by_state": PartQuery.camerasByState.text,
        ]
        for time in TimeRange.allCases {
            queries["device_reply_time_\(time.rawValue)"] = PartQuery.replies(of: device, time).text
            queries["device_agent_measures_\(time.rawValue)"] = PartQuery.usage(of: device, time).text
        }
        // The camera list writes its own two.
        let examples = try JSONDecoder().decode([Example].self, from: contract("page_queries"))
            .filter { !["cameras_not_online_first", "cameras_online"].contains($0.id) }
        #expect(queries == Dictionary(uniqueKeysWithValues: examples.map { ($0.id, $0.text) }))
        #expect(PartQuery.devices(.all, at: nil) == ExploreQuery(.devices).text)
    }
}
