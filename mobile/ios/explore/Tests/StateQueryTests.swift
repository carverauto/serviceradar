import Foundation
import ServiceRadarDashboards
import Testing

@testable import ServiceRadarExplore

@Suite struct StateQueryTests {
    private struct Example: Decodable {
        let id: String
        let text: String
    }

    private func time(_ raised: String) throws -> AlertTime {
        AlertTime(raised: try #require(Date(serverText: raised)), resolved: nil, now: context.now)
    }

    /// The server parses and runs each of these texts, so writing them exactly proves the query.
    @Test func theAppWritesTheQueriesOfTheContract() throws {
        let devices = ["sr:00000000-0000-4000-8000-0000000000d1", "sr:00000000-0000-4000-8000-0000000000d2"]
        let sites = ["SITE01", "SITE \"B\""]
        let outage = try time("2026-06-12T11:43:20Z")
        let queries: [String: PartQuery] = [
            "home_devices": .devicesByAvailability, "home_devices_by_type": .devicesByType,
            "home_alerts": .allOpenAlerts, "home_last_hours": .lastAlerts,
            "home_offline_by_site": .offlineBySite, "home_devices_of_alerts": .devices(devices),
            "home_offline_devices": .offlineDevices(), "home_offline_devices_of_sites": .offlineDevices(at: sites),
            "home_offline_by_type": .offlineByType(), "home_offline_by_type_of_site": .offlineByType(at: ["SITE01"]),
            "home_devices_by_site": .devicesBySite(sites), "alerts_by_severity": .alertsBySeverity,
            "alerts_resolved_count": .resolvedCount, "alert_reply_time": .replyTimes(of: devices[0], in: outage),
            "alert_metric": .metric("cpu.usage_percent", of: devices[0], in: try time("2026-06-12T07:45:00Z")),
            "alert_site": .devicesByAvailability(at: "SITE01"), "alert_other_alerts": .openAlerts(ofAny: devices),
            "alert_logs": .logs(ofAny: devices, in: outage),
        ]
        let examples = try JSONDecoder().decode([Example].self, from: contract("state_queries"))
        #expect(queries.mapValues(\.text) == Dictionary(uniqueKeysWithValues: examples.map { ($0.id, $0.text) }))
    }

    /// An answer has room for 500 points of one series.
    @Test(arguments: [(3, 60.0), (12, 300), (48, 900), (336, 3600), (3000, 21600)])
    func longerTimesHaveWiderPoints(hours: Double, step: Double) {
        let raised = context.now - hours * 3600 + 1800
        #expect(AlertTime(raised: raised, resolved: nil, now: context.now).step == step)
    }

    @Test func aResolvedAlertEndsShortlyAfterIt() {
        let time = AlertTime(raised: context.now - 7200, resolved: context.now - 3600, now: context.now)
        #expect(time.start == context.now - 9000 && time.end == context.now - 2700)
    }
}
