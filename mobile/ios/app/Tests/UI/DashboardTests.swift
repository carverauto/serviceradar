import XCTest

final class DashboardTests: XCTestCase {
    @MainActor func testTheHomeDashboardShowsEveryKindOfPanel() throws {
        let phone = try Phone(self)
        phone.signInFromStart()
        phone.openHomeDashboard()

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
        phone.openHomeDashboard()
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
        phone.openHomeDashboard()

        phone.tap("Site: SITE01")
        phone.screenshot("variable")
        phone.tap("SITE02")
        phone.see(phone.app.buttons["Site: SITE02"])

        phone.tap("Rows: 10")
        phone.write("25", in: phone.app.alerts.textFields.firstMatch)
        phone.tap("Apply")
        phone.see(phone.app.buttons["Rows: 25"])

        phone.tap("Time: Default time")
        phone.tap("Last 24 hours")
        phone.see(phone.app.buttons["Time: Last 24 hours"])
        // Every panel was loaded again for the new inputs.
        phone.see(text: "42")
    }

    @MainActor func testAFailedPanelAndAFailedDashboardCanBeTriedAgain() throws {
        let phone = try Phone(self)
        try StubServer.add(.init(path: StubServer.home, status: 503, retryAfter: 120, times: 1))
        try StubServer.add(.init(path: StubServer.home + "/panels/devices-online/data", status: 503, times: 1))
        phone.signInFromStart()
        phone.openHomeDashboard()
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in 2 minutes.")
        phone.screenshot("dashboard-failed")

        phone.tap("Try again")
        phone.see(textWith: "localhost:8443 cannot answer right now. Try again in a moment.")
        phone.screenshot("panel-failed")
        phone.tap("Try again")
        phone.see(text: "42")
    }
}
