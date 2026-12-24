import XCTest

final class DashboardTests: XCTestCase {
    @MainActor func testHomeShowsEveryKindOfPanel() throws {
        let phone = try Phone(self)
        phone.signInFromStart()

        // Two values side by side, then one panel after the other.
        phone.see(text: "42")
        phone.see(phone.labelled("Trend from "))
        phone.scroll(to: phone.labelled("Gauge at 87.5%, from 0% to 100%."))
        phone.scroll(to: phone.labelled("Availability 96%, from 0% to 100%."))
        phone.scroll(to: phone.labelled("Area chart from "))
        phone.scroll(to: phone.labelled("host01 port 1"))
        phone.scroll(to: phone.labelled("service-3"))
        phone.see(textWith: "No answer from 192.0.2.10")

        phone.scroll(to: phone.labelled("Only a part of the data is shown."))
        phone.scroll(to: phone.labelled("SITE02"))
        phone.scroll(to: phone.app.buttons["Open in browser"])
        phone.scroll(to: phone.element("Flows need StarRocks on this installation"))
    }

    @MainActor func testARowOfATableShowsAllItsCells() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        let row = phone.app.buttons.matching(NSPredicate(format: "label CONTAINS 'host01.example.com, Count: 3'"))
        phone.scroll(to: row.firstMatch).tap()
        phone.see(textWith: "Acknowledged")
        phone.screenshot("row-details")
        phone.tap("OK")
        phone.scroll(to: phone.element("Alerts by severity"))
    }

    @MainActor func testChangesAVariableAndTheTimeRange() throws {
        let phone = try Phone(self)
        phone.signInFromStart()

        phone.tap("Site: SITE01")
        phone.screenshot("variable")
        phone.tap("SITE02")
        phone.see(phone.app.buttons["Site: SITE02"])

        phone.tap("Rows: 10")
        phone.write("25", in: phone.app.alerts.textFields.firstMatch)
        phone.tap("Apply")
        phone.see(phone.app.buttons["Rows: 25"])

        phone.tap("Time: Default time")
        let panels = try Self.panels { _ in true }
        phone.tap("Last 24 hours")
        phone.see(phone.app.buttons["Time: Last 24 hours"])
        XCTAssertFalse(panels.isEmpty)
        phone.waitUntil("every panel asked again for the new inputs") {
            let asked = try? Self.panels { body in
                body.variables?["site"] == "SITE02" && body.variables?["limit"] == "25" && body.time == "last_24h"
            }
            return asked?.isSuperset(of: panels) == true
        }
        phone.see(text: "42")
    }

    /// The ids of the panels of the home dashboard that the app asked for with such inputs.
    private static func panels(askedWith isRight: (StubServer.Request.Body) -> Bool) throws -> Set<String> {
        let prefix = StubServer.home + "/panels/"
        return Set(
            try StubServer.requests().compactMap { request in
                guard request.path.hasPrefix(prefix), request.path.hasSuffix("/data"),
                    let body = request.body, isRight(body)
                else { return nil }
                return String(request.path.dropFirst(prefix.count).dropLast("/data".count))
            })
    }

    @MainActor func testAFailedPanelAndAFailedDashboardCanBeTriedAgain() throws {
        let phone = try Phone(self)
        try StubServer.add(.init(path: StubServer.home, status: 503, retryAfter: 120, times: 1))
        try StubServer.add(.init(path: StubServer.home + "/panels/devices-online/data", status: 503, times: 1))
        phone.signInFromStart()
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in 2 minutes.")
        phone.screenshot("dashboard-failed")

        phone.tap("Try again")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("panel-failed")
        phone.tap("Try again")
        phone.see(text: "42")
    }
}
